defmodule ExSemanticSearch.Search do
  @moduledoc """
  Hybrid semantic + keyword search using Reciprocal Rank Fusion (RRF).

  Combines cosine-similarity ranking from pgvector embeddings with
  PostgreSQL full-text search, merging results via RRF. Includes
  per-document deduplication and optional context expansion.
  """

  import Ecto.Query, only: [from: 2, dynamic: 1, dynamic: 2]
  import Pgvector.Ecto.Query
  require Logger
  alias ExSemanticSearch.Repo
  alias ExSemanticSearch.Schemas.{Chunk, Document}

  @candidate_multiplier 5
  @search_timeout_ms 30_000
  @default_limit 10
  @default_per_doc_limit 3

  @type search_result :: %{
          id: integer(),
          chunk_text: String.t(),
          chunk_meta: map(),
          document_id: integer(),
          document_title: String.t(),
          rrf_score: float()
        }

  @type search_opts :: [
          limit: pos_integer(),
          per_document_limit: pos_integer(),
          expand_context: boolean()
        ]

  @rrf_k Application.compile_env(:ex_semantic_search, [__MODULE__, :rrf_k], 60)

  @doc """
  Hybrid search combining vector similarity and full-text keyword matching.
  Uses Reciprocal Rank Fusion to merge results.

  ## Options

    * `:limit` - max results to return (default 10)
    * `:per_document_limit` - max chunks per document (default 3)
    * `:expand_context` - include neighboring chunks (default false)

  """
  @spec hybrid_search(String.t(), search_opts()) :: [search_result()]
  def hybrid_search(query, opts \\ []) do
    case ExSemanticSearch.Cache.get_search_results(query, opts) do
      nil ->
        results = do_hybrid_search(query, opts)
        ExSemanticSearch.Cache.put_search_results(query, opts, results)
        results

      cached ->
        cached
    end
  end

  defp do_hybrid_search(query, opts) do
    Logger.debug("Hybrid search query=#{inspect(query)}")

    limit = Keyword.get(opts, :limit, @default_limit)
    per_doc_limit = Keyword.get(opts, :per_document_limit, @default_per_doc_limit)
    expand_context = Keyword.get(opts, :expand_context, false)
    candidate_count = limit * @candidate_multiplier

    # Run semantic and keyword search in parallel — they are independent
    [semantic_results, keyword_results] =
      [
        fn -> semantic_search(query, candidate_count) end,
        fn -> keyword_search(query, candidate_count) end
      ]
      |> Enum.map(&Task.Supervisor.async(ExSemanticSearch.TaskSupervisor, &1))
      |> Task.await_many(@search_timeout_ms)

    semantic_results
    |> reciprocal_rank_fusion(keyword_results)
    |> deduplicate_by_document(per_doc_limit)
    |> Enum.take(limit)
    |> maybe_expand_context(expand_context)
    |> tap(fn results -> Logger.debug("Search returned #{length(results)} results") end)
  end

  defp semantic_search(query, n) do
    vec = ExSemanticSearch.Embed.embed_query!(query)

    from([c] in chunk_results(),
      order_by: cosine_distance(c.embedding, ^vec),
      limit: ^n
    )
    |> Repo.all()
  end

  # websearch_to_tsquery accepts free-form input ("quoted phrases", or, -exclude)
  # and, unlike to_tsquery, never raises on malformed syntax. `searchable_text`
  # is a generated tsvector column (see migrations), so it isn't in the schema.
  defp keyword_search(query, n) do
    from([c] in chunk_results(),
      where: fragment("searchable_text @@ websearch_to_tsquery('english', ?)", ^query),
      order_by:
        fragment("ts_rank_cd(searchable_text, websearch_to_tsquery('english', ?)) DESC", ^query),
      limit: ^n
    )
    |> Repo.all()
  end

  defp chunk_results do
    from(c in Chunk,
      join: d in Document,
      on: c.document_id == d.id,
      select: %{
        id: c.id,
        chunk_text: c.chunk_text,
        chunk_meta: c.chunk_meta,
        document_id: c.document_id,
        document_title: d.title
      }
    )
  end

  defp reciprocal_rank_fusion(semantic_results, keyword_results) do
    # Build a single map: id => {result, rrf_score} in one pass per list
    merged =
      semantic_results
      |> Enum.with_index(1)
      |> Enum.reduce(%{}, fn {result, rank}, acc ->
        score = 1.0 / (@rrf_k + rank)
        Map.put(acc, result.id, {result, score})
      end)

    merged =
      keyword_results
      |> Enum.with_index(1)
      |> Enum.reduce(merged, fn {result, rank}, acc ->
        score = 1.0 / (@rrf_k + rank)

        Map.update(acc, result.id, {result, score}, fn {existing, prev_score} ->
          {existing, prev_score + score}
        end)
      end)

    merged
    |> Map.values()
    |> Enum.map(fn {result, score} -> Map.put(result, :rrf_score, score) end)
    |> Enum.sort_by(& &1.rrf_score, :desc)
  end

  defp deduplicate_by_document(results, per_doc_limit) do
    {deduped, _counts} =
      Enum.reduce(results, {[], %{}}, fn result, {acc, counts} ->
        doc_count = Map.get(counts, result.document_id, 0)

        if doc_count < per_doc_limit do
          {[result | acc], Map.put(counts, result.document_id, doc_count + 1)}
        else
          {acc, counts}
        end
      end)

    Enum.reverse(deduped)
  end

  defp maybe_expand_context(results, false), do: results

  defp maybe_expand_context(results, true) do
    # Collect all (document_id, neighbor_index) pairs in a single pass
    neighbor_requests =
      results
      |> Enum.flat_map(fn result ->
        meta = result.chunk_meta || %{}

        case Map.get(meta, "chunk_index") do
          nil -> []
          idx -> [{result.document_id, idx - 1}, {result.document_id, idx + 1}]
        end
      end)
      |> Enum.uniq()

    # Fetch all neighbors in a single batch query
    neighbors_map = fetch_neighbor_chunks_batch(neighbor_requests)

    Enum.map(results, fn result ->
      meta = result.chunk_meta || %{}

      case Map.get(meta, "chunk_index") do
        nil ->
          Map.put(result, :context_chunks, [])

        idx ->
          prev = Map.get(neighbors_map, {result.document_id, idx - 1})
          next = Map.get(neighbors_map, {result.document_id, idx + 1})
          chunks = Enum.reject([prev, next], &is_nil/1)
          Map.put(result, :context_chunks, chunks)
      end
    end)
  end

  defp fetch_neighbor_chunks_batch([]), do: %{}

  defp fetch_neighbor_chunks_batch(requests) do
    # Build OR conditions for all (document_id, chunk_index) pairs
    conditions =
      Enum.reduce(requests, dynamic(false), fn {doc_id, idx}, acc ->
        dynamic(
          [c],
          ^acc or
            (c.document_id == ^doc_id and
               fragment("(chunk_meta->>'chunk_index')::int = ?", ^idx))
        )
      end)

    from(c in Chunk,
      where: ^conditions,
      select: %{
        document_id: c.document_id,
        chunk_text: c.chunk_text,
        chunk_meta: c.chunk_meta
      }
    )
    |> Repo.all()
    |> Map.new(fn row ->
      idx = get_in(row, [:chunk_meta, "chunk_index"])
      {{row.document_id, idx}, %{chunk_text: row.chunk_text, chunk_meta: row.chunk_meta}}
    end)
  end
end
