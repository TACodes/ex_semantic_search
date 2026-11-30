defmodule Mix.Tasks.Search.Eval do
  @moduledoc """
  Measures search quality and speed against questions with known answers.

  The question file (default `test/data/eval/questions.json`) lists documents
  and questions. Each answerable question names the document that answers it
  and one or more short answer phrases; a result counts as correct when it
  comes from that document and contains one of the phrases (compared
  ignoring case, spacing and punctuation). Questions with `"doc": null` have
  no answer in the documents and are used to calibrate the relevance labels.

  Runs in the test environment by default, so it never touches your library:
  it ingests the documents into the test database, runs every question,
  prints Hit@1/5/10 and MRR@10 per document type and overall, search latency,
  ingestion speed and chunk sizes, then deletes what it ingested.

  ## Usage

      mix search.eval
      mix search.eval --questions my_questions.json --out results.json
      mix search.eval --no-rerank
      mix search.eval --reranker BAAI/bge-reranker-base
      mix search.eval --mode semantic        # or keyword
      mix search.eval --keep                 # keep documents for faster reruns
      mix search.eval --fresh --keep         # re-ingest (after a parser or model change), then keep
      mix search.eval --no-infer-headings    # ingest without numbered-heading inference
      mix search.eval --keep --set rerank_candidates=20 --set per_document_limit=none

  `--set` overrides any `ExSemanticSearch.Search` setting for this run.

  """
  use Mix.Task

  import Ecto.Query, only: [from: 2]

  alias ExSemanticSearch.{Cache, Embed, Repo, Search, Store}
  alias ExSemanticSearch.Schemas.{Chunk, Document}

  @shortdoc "Evaluate search quality on questions with known answers"

  @default_questions "test/data/eval/questions.json"
  @title_prefix "[eval] "
  @k 10

  @switches [
    questions: :string,
    out: :string,
    rerank: :boolean,
    reranker: :string,
    mode: :string,
    keep: :boolean,
    fresh: :boolean,
    infer_headings: :boolean,
    set: :keep
  ]

  @impl true
  def run(args) do
    {opts, _rest} = OptionParser.parse!(args, strict: @switches)

    apply_settings(Keyword.get_values(opts, :set))

    if opts[:infer_headings] == false do
      Application.put_env(:ex_semantic_search, ExSemanticSearch.FileParser.Headings,
        enabled: false
      )

      info("Heading inference: off")
    end

    if reranker = opts[:reranker] do
      Application.put_env(:ex_semantic_search, ExSemanticSearch.Rerank,
        enabled: true,
        model_repo: {:hf, reranker}
      )
    end

    # A database of its own: never the test database or your library
    ExSemanticSearch.CLI.use_scratch_database("ex_semantic_search_eval")
    Mix.Task.run("ecto.create", ["--quiet"])
    Mix.Task.run("ecto.migrate", ["--quiet"])
    ExSemanticSearch.CLI.start_app()

    spec = opts |> Keyword.get(:questions, @default_questions) |> File.read!() |> Jason.decode!()
    {documents, questions} = available(spec["documents"], spec["questions"])

    Cache.invalidate_all()
    header("INGESTION")

    try do
      {doc_ids, ingest_stats} =
        ingest_all(documents, opts[:keep] == true and opts[:fresh] != true)

      check_answer_keys(questions, doc_ids)

      header("SEARCH")
      search_opts = search_opts(opts)
      stages = track_stage_times()
      results = Enum.map(questions, &evaluate_question(&1, doc_ids, search_opts))

      report =
        results
        |> build_report(documents, ingest_stats, search_opts)
        |> Map.put(:stage_ms, stage_report(stages))

      print_report(report)

      if out = opts[:out] do
        File.write!(out, Jason.encode!(report, pretty: true))
        info("\nWrote #{out}")
      end
    after
      unless opts[:keep], do: remove_eval_documents()
      Cache.invalidate_all()
    end
  end

  defp search_opts(opts) do
    mode =
      case opts[:mode] do
        nil -> :hybrid
        mode when mode in ~w(hybrid semantic keyword) -> String.to_existing_atom(mode)
        other -> Mix.raise("--mode must be hybrid, semantic or keyword, got: #{other}")
      end

    [
      limit: @k,
      per_document_limit: Search.setting(:per_document_limit),
      mode: mode,
      rerank: Keyword.get(opts, :rerank, true)
    ]
  end

  # Third-party documents aren't in the repository: evaluate the ones on disk
  # and say which are missing
  defp available(documents, questions) do
    {present, missing} = Enum.split_with(documents, &File.exists?(&1["path"]))

    if present == [] do
      Mix.raise(
        "None of the evaluation documents is on disk. They aren't in the repository; " <>
          "test/data/SOURCES.md says where to download them."
      )
    end

    if missing != [] do
      missing_ids = MapSet.new(missing, & &1["id"])
      skipped = Enum.count(questions, &MapSet.member?(missing_ids, &1["doc"]))

      info(
        "Skipping #{length(missing)} missing document(s) and their #{skipped} question(s): " <>
          Enum.map_join(missing, ", ", & &1["path"]) <> " (see test/data/SOURCES.md)"
      )

      {present, Enum.reject(questions, &MapSet.member?(missing_ids, &1["doc"]))}
    else
      {present, questions}
    end
  end

  # "key=value" pairs: integers, floats and "none"/"nil" are converted
  defp apply_settings([]), do: :ok

  defp apply_settings(pairs) do
    overrides =
      Enum.map(pairs, fn pair ->
        case String.split(pair, "=", parts: 2) do
          [key, value] -> {String.to_atom(key), parse_value(value)}
          _ -> Mix.raise("--set expects key=value, got: #{pair}")
        end
      end)

    current = Application.get_env(:ex_semantic_search, Search, [])
    Application.put_env(:ex_semantic_search, Search, Keyword.merge(current, overrides))
    info("Settings: #{inspect(overrides)}")
  end

  defp parse_value(value) when value in ["none", "nil"], do: nil
  defp parse_value("true"), do: true
  defp parse_value("false"), do: false

  defp parse_value(value) do
    case Integer.parse(value) do
      {int, ""} ->
        int

      _ ->
        case Float.parse(value) do
          {float, ""} -> float
          _ -> value
        end
    end
  end

  # Collects the duration of each search stage from telemetry
  defp track_stage_times do
    table = :ets.new(:eval_stage_times, [:public, :bag])

    events =
      for stage <- [:embed, :semantic, :keyword, :rerank],
          do: [:ex_semantic_search, :search, stage, :stop]

    :telemetry.attach_many(
      "search-eval-stages",
      events,
      fn [_, _, stage, :stop], %{duration: duration}, _meta, table ->
        :ets.insert(table, {stage, System.convert_time_unit(duration, :native, :millisecond)})
      end,
      table
    )

    table
  end

  defp stage_report(table) do
    :telemetry.detach("search-eval-stages")

    table
    |> :ets.tab2list()
    |> Enum.group_by(&elem(&1, 0), &elem(&1, 1))
    |> Map.new(fn {stage, values} ->
      sorted = Enum.sort(values)
      {stage, %{p50: percentile(sorted, 0.5), p95: percentile(sorted, 0.95)}}
    end)
  end

  # --- Ingestion --------------------------------------------------------------

  defp ingest_all(documents, keep?) do
    existing =
      if keep?,
        do: existing_eval_documents(),
        else:
          (
            remove_eval_documents()
            %{}
          )

    {entries, stats} =
      Enum.map_reduce(documents, %{seconds: 0.0, chunks: 0}, fn doc, acc ->
        title = @title_prefix <> doc["title"]

        case existing[title] do
          %Document{status: "ready"} = record ->
            info("  #{String.pad_trailing(doc["id"], 9)} reused (#{record.chunk_count} chunks)")
            {{doc["id"], record.id}, acc}

          _ ->
            {record, seconds} = ingest_one(doc, title)

            {{doc["id"], record.id},
             %{acc | seconds: acc.seconds + seconds, chunks: acc.chunks + record.chunk_count}}
        end
      end)

    {Map.new(entries), stats}
  end

  defp ingest_one(doc, title) do
    {time_us, result} =
      :timer.tc(fn ->
        Store.create_from_file(doc["path"], Path.basename(doc["path"]),
          title: title,
          source: "import",
          process: :sync
        )
      end)

    record =
      case result do
        {:ok, record} -> record
        other -> Mix.raise("Could not ingest #{doc["path"]}: #{inspect(other)}")
      end

    seconds = time_us / 1_000_000

    info(
      "  #{String.pad_trailing(doc["id"], 9)} #{record.chunk_count} chunks" <>
        pages(record) <> " in #{Float.round(seconds, 1)}s"
    )

    {record, seconds}
  end

  defp pages(%{page_count: nil}), do: ""
  defp pages(%{page_count: n}), do: ", #{n} pages"

  defp existing_eval_documents do
    Store.list_documents()
    |> Enum.filter(&String.starts_with?(&1.title, @title_prefix))
    |> Map.new(&{&1.title, &1})
  end

  defp remove_eval_documents do
    Store.list_documents()
    |> Enum.filter(&String.starts_with?(&1.title, @title_prefix))
    |> Enum.each(&Store.delete_document(&1.id))
  end

  # An answer phrase that no single chunk contains can't be found by any
  # search: report it as a data or chunking problem, not a search miss.
  defp check_answer_keys(questions, doc_ids) do
    unreachable =
      for %{"doc" => doc, "keys" => keys} = q <- questions, doc != nil do
        normalized =
          from(c in Chunk,
            where: c.document_id == ^doc_ids[doc],
            select: %{heading: c.heading, chunk_text: c.chunk_text}
          )
          |> Repo.all()
          |> Enum.map(&(&1 |> searchable() |> normalize()))

        found =
          Enum.any?(keys, fn k -> Enum.any?(normalized, &String.contains?(&1, normalize(k))) end)

        if found, do: [], else: ["[#{doc}] #{q["q"]}"]
      end
      |> List.flatten()

    if unreachable != [] do
      info("\nWARNING: no single chunk contains the answer phrase for:")
      Enum.each(unreachable, &info("  - #{&1}"))
    end
  end

  # --- Search -----------------------------------------------------------------

  defp evaluate_question(question, doc_ids, search_opts) do
    Cache.invalidate_all()
    %{results: results, ms: ms} = Search.search(question["q"], search_opts)

    rank =
      case question["doc"] do
        nil ->
          nil

        doc ->
          expected_id = doc_ids[doc]
          keys = Enum.map(question["keys"], &normalize/1)

          results
          |> Enum.take(@k)
          |> Enum.find_index(fn r ->
            r.document_id == expected_id and
              Enum.any?(keys, &String.contains?(normalize(searchable(r)), &1))
          end)
          |> case do
            nil -> nil
            index -> index + 1
          end
      end

    top = List.first(results)

    %{
      question: question["q"],
      doc: question["doc"],
      rank: rank,
      ms: ms,
      top_probability: top && top.probability
    }
  end

  # --- Report -----------------------------------------------------------------

  defp build_report(results, documents, ingest_stats, search_opts) do
    types = Map.new(documents, &{&1["id"], &1["type"]})
    answerable = Enum.filter(results, & &1.doc)
    latencies = results |> Enum.map(& &1.ms) |> Enum.sort()

    %{
      config: %{
        embedding_model: Embed.model_name(),
        reranker: if(search_opts[:rerank], do: ExSemanticSearch.Rerank.model_name()),
        mode: search_opts[:mode]
      },
      overall: metrics(answerable),
      by_type:
        answerable
        |> Enum.group_by(&types[&1.doc])
        |> Map.new(fn {type, rs} -> {type, metrics(rs)} end),
      latency_ms: %{p50: percentile(latencies, 0.5), p95: percentile(latencies, 0.95)},
      ingestion: %{
        seconds: Float.round(ingest_stats.seconds, 1),
        chunks: ingest_stats.chunks,
        chunks_per_second:
          if(ingest_stats.seconds > 0,
            do: Float.round(ingest_stats.chunks / ingest_stats.seconds, 1)
          )
      },
      chunks: chunk_stats(),
      calibration: %{
        correct_top: probabilities(for r <- answerable, r.rank == 1, do: r.top_probability),
        unanswerable_top: probabilities(for r <- results, r.doc == nil, do: r.top_probability)
      },
      misses: for(r <- answerable, r.rank == nil, do: %{doc: r.doc, question: r.question}),
      # Every question's rank, so two runs can be compared question by question
      questions:
        Enum.map(results, fn r ->
          %{
            question: r.question,
            doc: r.doc,
            type: types[r.doc],
            rank: r.rank,
            top_probability: r.top_probability && Float.round(r.top_probability, 3)
          }
        end)
    }
  end

  defp chunk_stats do
    limit = Embed.chunk_token_limit()

    %{count: count, max: max, avg: avg, over: over} =
      Repo.one(
        from(c in Chunk,
          join: d in Document,
          on: d.id == c.document_id,
          where: like(d.title, ^"#{@title_prefix}%"),
          select: %{
            count: count(c.id),
            max: max(c.token_count),
            avg: type(avg(c.token_count), :float),
            over: filter(count(c.id), c.token_count > ^limit)
          }
        )
      )

    %{
      count: count,
      max_tokens: max,
      avg_tokens: avg && round(avg),
      over_limit: over,
      limit: limit
    }
  end

  defp probabilities(values) do
    values = values |> Enum.reject(&is_nil/1) |> Enum.sort()

    if values == [] do
      %{}
    else
      %{
        min: Float.round(hd(values), 3),
        p10: Float.round(percentile(values, 0.1), 3),
        median: Float.round(percentile(values, 0.5), 3),
        p90: Float.round(percentile(values, 0.9), 3),
        max: Float.round(List.last(values), 3)
      }
    end
  end

  defp metrics(results) do
    n = length(results)
    hit = fn k -> Enum.count(results, &(&1.rank && &1.rank <= k)) / max(n, 1) end
    mrr = Enum.sum(Enum.map(results, fn r -> if r.rank, do: 1 / r.rank, else: 0 end)) / max(n, 1)

    %{
      questions: n,
      hit1: Float.round(hit.(1), 3),
      hit5: Float.round(hit.(5), 3),
      hit10: Float.round(hit.(10), 3),
      mrr10: Float.round(mrr, 3)
    }
  end

  defp percentile([], _p), do: 0

  defp percentile(sorted, p) do
    Enum.at(sorted, min(length(sorted) - 1, round(p * (length(sorted) - 1))))
  end

  defp print_report(report) do
    header("RESULTS")
    c = report.config
    info("Embedding: #{c.embedding_model} | Reranker: #{c.reranker || "off"} | Mode: #{c.mode}\n")
    info(String.pad_trailing("type", 12) <> "   n  Hit@1  Hit@5  Hit@10  MRR@10")

    for {type, m} <- Enum.sort(report.by_type) ++ [{"OVERALL", report.overall}] do
      info(
        String.pad_trailing(type, 12) <>
          String.pad_leading("#{m.questions}", 4) <>
          Enum.map_join([m.hit1, m.hit5, m.hit10, m.mrr10], "", &pct/1)
      )
    end

    info(
      "\nSearch latency (cold cache): p50 #{report.latency_ms.p50} ms, " <>
        "p95 #{report.latency_ms.p95} ms"
    )

    stages =
      report.stage_ms
      |> Enum.sort_by(fn {stage, _} ->
        Enum.find_index([:embed, :semantic, :keyword, :rerank], &(&1 == stage))
      end)
      |> Enum.map_join(", ", fn {stage, %{p50: p50, p95: p95}} -> "#{stage} #{p50}/#{p95}" end)

    info("Per stage (p50/p95 ms): #{stages}")

    if report.ingestion.chunks > 0 do
      info(
        "Ingestion: #{report.ingestion.chunks} chunks in #{report.ingestion.seconds}s " <>
          "(#{report.ingestion.chunks_per_second} chunks/s, including parsing)"
      )
    end

    ch = report.chunks

    info(
      "Chunks: #{ch.count}, avg #{ch.avg_tokens} tokens, max #{ch.max_tokens}, " <>
        "#{ch.over_limit} over the #{ch.limit}-token limit"
    )

    if report.calibration.correct_top != %{} do
      info("\nReranker probability of the top result:")
      info("  correct answers:       #{inspect(report.calibration.correct_top)}")
      info("  unanswerable questions: #{inspect(report.calibration.unanswerable_top)}")
    end

    if report.misses != [] do
      info("\nNot found in top #{@k}:")
      Enum.each(report.misses, &info("  [#{&1.doc}] #{&1.question}"))
    end
  end

  defp pct(value), do: String.pad_leading("#{Float.round(value * 100, 1)}", 7)

  # A result is judged on its section heading and text together, as the
  # reranker sees it: an answer can be the heading itself
  defp searchable(%{heading: nil, chunk_text: text}), do: text
  defp searchable(%{heading: heading, chunk_text: text}), do: heading <> "\n" <> text

  # Ignore case, spacing, punctuation and ligatures so extraction quirks
  # (hyphenation, "ﬁ", curly quotes) don't decide whether an answer matches.
  defp normalize(text) do
    text
    |> :unicode.characters_to_nfkc_binary()
    |> String.downcase()
    |> String.replace(~r/[^\p{L}\p{N}]+/u, "")
  end

  defp header(text), do: info("\n== #{text} ==")
  defp info(text), do: Mix.shell().info(text)
end
