defmodule ExSemanticSearch.Search do
  @moduledoc """
  Hybrid search: vector similarity + keyword matching, fused with weighted
  Reciprocal Rank Fusion (RRF), then reranked with a cross-encoder.

  ## Pipeline

  1. **Vector search** (pgvector HNSW) and **keyword search** (PostgreSQL
     full-text) each return up to `:candidates` chunks, in parallel.
  2. **RRF** merges the two rankings.
  3. The top `:rerank_candidates` are **reranked** by `ExSemanticSearch.Rerank`,
     whose score also gives each result a relevance label.
  4. Optionally, at most `:per_document_limit` chunks per document are kept
     (off by default: the best passages often come from the same document).

  Results are cached per query and filters until a document changes.
  """

  import Ecto.Query, only: [from: 2, where: 3, dynamic: 2]
  import Pgvector.Ecto.Query
  require Logger

  alias ExSemanticSearch.{Cache, Embed, Repo, Rerank}
  alias ExSemanticSearch.Schemas.{Chunk, Document}

  # Read at runtime (`config :ex_semantic_search, ExSemanticSearch.Search`),
  # so they can be tuned without recompiling (see `mix search.eval --set`)
  @defaults [
    rrf_k: 60,
    semantic_weight: 1.0,
    keyword_weight: 1.0,
    candidates: 60,
    rerank_candidates: 20,
    ef_search: 200,
    strong_threshold: 0.5,
    possible_threshold: 0.1,
    # No cap by default: capping pushed answers out of the top 10 (mix search.eval)
    per_document_limit: nil
  ]

  @search_timeout_ms 30_000
  @default_limit 30

  # Markers ts_headline puts around matched words; control characters never
  # occur in stored text (the parser strips them)
  @mark_start "\u0002"
  @mark_stop "\u0003"

  @type relevance :: :strong | :possible | :weak

  @type result :: %{
          id: integer(),
          chunk_text: String.t(),
          heading: String.t() | nil,
          page_start: pos_integer() | nil,
          page_end: pos_integer() | nil,
          chunk_index: non_neg_integer(),
          document_id: integer(),
          document_title: String.t(),
          document_filename: String.t() | nil,
          document_content_type: String.t() | nil,
          rrf_score: float(),
          score: float() | nil,
          probability: float() | nil,
          relevance: relevance() | nil
        }

  @type search_opts :: [
          limit: pos_integer(),
          per_document_limit: pos_integer() | nil,
          document_ids: [integer()],
          tags: [String.t()],
          mode: :hybrid | :semantic | :keyword,
          rerank: boolean()
        ]

  @doc """
  Searches and returns `%{results: [result], reranked: boolean, ms: integer}`.

  ## Options

    * `:limit` - maximum results (default #{@default_limit})
    * `:per_document_limit` - maximum chunks per document (default: no limit)
    * `:document_ids` - only search these documents
    * `:tags` - only search documents with any of these tags
    * `:mode` - `:hybrid` (default), `:semantic` or `:keyword`
    * `:rerank` - rerank with the cross-encoder (default: when enabled)

  """
  @spec search(String.t(), search_opts()) :: %{
          results: [result()],
          reranked: boolean(),
          ms: non_neg_integer()
        }
  def search(query, opts \\ []) when is_binary(query) do
    opts = normalize_opts(opts)
    started = System.monotonic_time()

    {results, reranked} =
      case Cache.get_search_results(query, opts) do
        nil ->
          value = run(query, opts)
          Cache.put_search_results(query, opts, value)
          value

        cached ->
          cached
      end

    ms = System.convert_time_unit(System.monotonic_time() - started, :native, :millisecond)
    %{results: results, reranked: reranked, ms: ms}
  end

  @doc """
  Compatibility wrapper returning only the result list. Accepts the options
  of `search/2` plus `:expand_context` (adds `:context_chunks`).
  """
  @spec hybrid_search(String.t(), keyword()) :: [result()]
  def hybrid_search(query, opts \\ []) do
    {expand, opts} = Keyword.pop(opts, :expand_context, false)
    %{results: results} = search(query, opts)

    if expand do
      Enum.map(results, fn r -> Map.put(r, :context_chunks, neighbors(r)) end)
    else
      results
    end
  end

  @doc "Maps a reranker probability to a relevance label."
  @spec relevance(float() | nil) :: relevance() | nil
  def relevance(nil), do: nil

  def relevance(p) do
    cond do
      p >= setting(:strong_threshold) -> :strong
      p >= setting(:possible_threshold) -> :possible
      true -> :weak
    end
  end

  @doc "A search setting, from the application config or its default."
  @spec setting(atom()) :: term()
  def setting(key) do
    :ex_semantic_search
    |> Application.get_env(__MODULE__, [])
    |> Keyword.get(key, Keyword.fetch!(@defaults, key))
  end

  defp normalize_opts(opts) do
    rerank = Keyword.get(opts, :rerank, true) and Rerank.enabled?()

    [
      limit: Keyword.get(opts, :limit, @default_limit),
      per_document_limit: Keyword.get(opts, :per_document_limit, setting(:per_document_limit)),
      document_ids: opts |> Keyword.get(:document_ids, []) |> Enum.sort(),
      tags: opts |> Keyword.get(:tags, []) |> Enum.sort(),
      mode: Keyword.get(opts, :mode, :hybrid),
      rerank: rerank
    ]
  end

  # --- Pipeline -------------------------------------------------------------------

  defp run(query, opts) do
    Logger.debug("Search query=#{inspect(query)} opts=#{inspect(opts)}")
    filters = Keyword.take(opts, [:document_ids, :tags])

    {semantic, keyword} = retrieve(query, opts[:mode], filters)

    candidates =
      semantic
      |> fuse(keyword)
      |> Enum.take(if opts[:rerank], do: setting(:rerank_candidates), else: setting(:candidates))

    results =
      candidates
      |> maybe_rerank(query, opts[:rerank])
      |> limit_per_document(per_document_limit(opts))
      |> Enum.take(opts[:limit])

    {results, opts[:rerank]}
  end

  defp retrieve(query, mode, filters) do
    tasks = [
      if(mode in [:hybrid, :semantic], do: fn -> semantic_search(query, filters) end),
      if(mode in [:hybrid, :keyword], do: fn -> keyword_search(query, filters) end)
    ]

    [semantic, keyword] =
      tasks
      |> Enum.map(fn
        nil -> nil
        fun -> Task.Supervisor.async(ExSemanticSearch.TaskSupervisor, fun)
      end)
      |> Enum.map(fn
        nil -> []
        task -> Task.await(task, @search_timeout_ms)
      end)

    {semantic, keyword}
  end

  # One document selected: show all its matches, not just the first few
  defp per_document_limit(opts) do
    if length(opts[:document_ids]) == 1, do: nil, else: opts[:per_document_limit]
  end

  defp semantic_search(query, filters) do
    vector = timed(:embed, fn -> Embed.embed_query!(query) end)

    timed(:semantic, fn ->
      {:ok, rows} = Repo.transact(fn -> {:ok, nearest_chunks(vector, filters)} end)
      # relaxed_order can return rows slightly out of order
      Enum.sort_by(rows, & &1.distance)
    end)
  end

  # Must run inside a transaction for SET LOCAL. HNSW returns at most
  # ef_search rows, and filters are applied after the index scan; iterative
  # scans keep filtered searches complete.
  defp nearest_chunks(vector, filters) do
    Repo.query!("SET LOCAL hnsw.ef_search = #{Integer.to_string(setting(:ef_search))}")

    if filtered?(filters) do
      Repo.query!("SET LOCAL hnsw.iterative_scan = relaxed_order")
    end

    filters
    |> chunk_results()
    |> then(
      &from([c] in &1,
        where: not is_nil(c.embedding),
        order_by: cosine_distance(c.embedding, ^vector),
        limit: ^setting(:candidates),
        select_merge: %{distance: cosine_distance(c.embedding, ^vector)}
      )
    )
    |> Repo.all()
  end

  # Matches all query words first; if that finds fewer than the candidate
  # count, fills up with chunks matching any word, ranked by how many and how
  # often they match. Long natural-language questions rarely match every
  # word. Queries using search syntax ("phrases", OR, -exclude) are taken
  # literally.
  defp keyword_search(query, filters) do
    timed(:keyword, fn ->
      base = chunk_results(filters)

      q =
        if advanced_syntax?(query) do
          from([c] in base,
            where: fragment("searchable_text @@ websearch_to_tsquery('english', ?)", ^query),
            order_by:
              fragment(
                "ts_rank_cd(searchable_text, websearch_to_tsquery('english', ?)) DESC",
                ^query
              ),
            limit: ^setting(:candidates)
          )
        else
          any_word = or_tsquery(query)

          from([c] in base,
            where: fragment("searchable_text @@ ?::text::tsquery", ^any_word),
            order_by: [
              desc: fragment("searchable_text @@ websearch_to_tsquery('english', ?)", ^query),
              desc:
                fragment(
                  "ts_rank_cd(searchable_text, websearch_to_tsquery('english', ?))",
                  ^query
                ),
              desc: fragment("ts_rank(searchable_text, ?::text::tsquery)", ^any_word)
            ],
            limit: ^setting(:candidates)
          )
        end

      Repo.all(q)
    end)
  end

  # Only an upper-case OR is the operator: "health or religious beliefs" in a
  # question is ordinary text, and treating it as syntax would require every
  # other word of the question to match
  defp advanced_syntax?(query), do: Regex.match?(~r/"|(^|\s)-\S|\sOR\s/u, query)

  # 'cash' & 'flow' & '2024'  ->  'cash' | 'flow' | '2024'
  defp or_tsquery(query) do
    %{rows: [[and_query]]} =
      Repo.query!("SELECT plainto_tsquery('english', $1)::text", [query])

    String.replace(and_query, " & ", " | ")
  end

  defp chunk_results(filters) do
    from(c in Chunk, join: d in Document, as: :document, on: c.document_id == d.id)
    |> apply_filters(filters)
    |> then(
      &from([c, d] in &1,
        select: %{
          id: c.id,
          chunk_text: c.chunk_text,
          heading: c.heading,
          page_start: c.page_start,
          page_end: c.page_end,
          chunk_index: c.chunk_index,
          document_id: c.document_id,
          document_title: d.title,
          document_filename: d.filename,
          document_content_type: d.content_type
        }
      )
    )
  end

  defp apply_filters(query, filters) do
    conditions =
      Enum.reduce(filters, true, fn
        {:document_ids, []}, acc -> acc
        {:document_ids, ids}, acc -> dynamic([c], ^acc and c.document_id in ^ids)
        {:tags, []}, acc -> acc
        {:tags, tags}, acc -> dynamic([document: d], ^acc and fragment("? && ?", d.tags, ^tags))
      end)

    where(query, [c], ^conditions)
  end

  defp filtered?(filters), do: Enum.any?(filters, fn {_k, v} -> v != [] end)

  defp fuse(semantic, keyword) do
    semantic
    |> add_ranks(setting(:semantic_weight), %{})
    |> then(&add_ranks(keyword, setting(:keyword_weight), &1))
    |> Map.values()
    |> Enum.map(fn {result, score} ->
      result |> Map.delete(:distance) |> Map.put(:rrf_score, score)
    end)
    |> Enum.sort_by(& &1.rrf_score, :desc)
  end

  defp add_ranks(results, weight, acc) do
    results
    |> Enum.with_index(1)
    |> Enum.reduce(acc, fn {result, rank}, acc ->
      score = weight / (setting(:rrf_k) + rank)
      Map.update(acc, result.id, {result, score}, fn {r, prev} -> {r, prev + score} end)
    end)
  end

  defp maybe_rerank(results, _query, false) do
    Enum.map(results, &Map.merge(&1, %{score: nil, probability: nil, relevance: nil}))
  end

  defp maybe_rerank([], _query, true), do: []

  defp maybe_rerank(results, query, true) do
    scores = timed(:rerank, fn -> Rerank.score(query, Enum.map(results, &passage/1)) end)

    results
    |> Enum.zip(scores)
    |> Enum.map(fn {result, score} ->
      p = Rerank.probability(score)
      Map.merge(result, %{score: score, probability: p, relevance: relevance(p)})
    end)
    |> Enum.sort_by(& &1.score, :desc)
  end

  # What the reranker reads: the section heading, then the passage. Adding
  # the document title was tried and made legal results worse (ARCHITECTURE §12)
  defp passage(%{heading: nil, chunk_text: text}), do: text
  defp passage(%{heading: heading, chunk_text: text}), do: heading <> "\n" <> text

  defp limit_per_document(results, nil), do: results

  defp limit_per_document(results, per_doc_limit) do
    {kept, _counts} =
      Enum.reduce(results, {[], %{}}, fn result, {acc, counts} ->
        count = Map.get(counts, result.document_id, 0)

        if count < per_doc_limit,
          do: {[result | acc], Map.put(counts, result.document_id, count + 1)},
          else: {acc, counts}
      end)

    Enum.reverse(kept)
  end

  defp timed(stage, fun) do
    :telemetry.span([:ex_semantic_search, :search, stage], %{}, fn -> {fun.(), %{}} end)
  end

  # --- Context and highlighting ---------------------------------------------------

  @doc "The chunks just before and after a result, for \"show surrounding text\"."
  @spec neighbors(%{document_id: integer(), chunk_index: integer()}) :: [map()]
  def neighbors(%{document_id: document_id, chunk_index: index}) when is_integer(index) do
    from(c in Chunk,
      where: c.document_id == ^document_id and c.chunk_index in [^(index - 1), ^(index + 1)],
      order_by: c.chunk_index,
      select: %{
        chunk_index: c.chunk_index,
        chunk_text: c.chunk_text,
        page_start: c.page_start,
        page_end: c.page_end
      }
    )
    |> Repo.all()
  end

  def neighbors(_result), do: []

  @doc """
  Splits each result's text into plain and highlighted segments, marking the
  query's words (stemmed, so "renews" matches "renewal"). Returns
  `%{chunk_id => [{:text | :mark, String.t()}]}`; the caller renders the
  segments with normal HTML escaping.
  """
  @spec highlight([%{id: integer()}], String.t()) :: %{integer() => [{:text | :mark, String.t()}]}
  def highlight([], _query), do: %{}

  def highlight(results, query) do
    ids = Enum.map(results, & &1.id)
    options = "HighlightAll=true, StartSel=#{@mark_start}, StopSel=#{@mark_stop}"

    from(c in Chunk,
      where: c.id in ^ids,
      select:
        {c.id,
         fragment(
           "ts_headline('english', ?, ?::text::tsquery, ?)",
           c.chunk_text,
           ^or_tsquery(query),
           ^options
         )}
    )
    |> Repo.all()
    |> Map.new(fn {id, marked} -> {id, segments(marked)} end)
  end

  defp segments(marked) do
    marked
    |> String.split(@mark_start)
    |> Enum.with_index()
    |> Enum.flat_map(fn
      {part, 0} ->
        [{:text, part}]

      {part, _} ->
        case String.split(part, @mark_stop, parts: 2) do
          [mark, rest] -> [{:mark, mark}, {:text, rest}]
          [text] -> [{:text, text}]
        end
    end)
    |> Enum.reject(fn {_kind, text} -> text == "" end)
  end
end
