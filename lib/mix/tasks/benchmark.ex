defmodule Mix.Tasks.Benchmark do
  @moduledoc """
  Benchmarks ingestion and search performance with the sample documents in
  `test/data`.

  Only the documents ingested by the benchmark are deleted afterwards, so it
  is safe to run against a database that already contains data. Note that the
  search results will include matches from those existing documents.

  Usage: mix benchmark
  """
  use Mix.Task

  import Ecto.Query, only: [from: 2]

  alias ExSemanticSearch.{Cache, Chunker, FileParser, Repo, Search, Store}
  alias ExSemanticSearch.Schemas.Chunk

  @shortdoc "Benchmark ingestion and search performance"

  @queries [
    "What was the cash flow for 2024?",
    "revenue growth year over year",
    "employee headcount and hiring",
    "artificial intelligence investments",
    "risk factors and legal proceedings"
  ]

  @impl true
  def run(_args) do
    Mix.Task.run("app.start")

    data_dir = Path.join(File.cwd!(), "test/data")
    Cache.invalidate_all()

    header("INGESTION BENCHMARK")

    doc_ids = [
      benchmark_ingest("Google 10-K", Path.join(data_dir, "goog-10-k.pdf")),
      benchmark_ingest("Meta 10-K", Path.join(data_dir, "meta-10-k.md"))
    ]

    try do
      benchmark_search()
      search_quality_check()
      system_stats()
    after
      Enum.each(doc_ids, &Store.delete_document/1)
      Cache.invalidate_all()
    end
  end

  defp benchmark_ingest(title, path) do
    {{:ok, text}, parse_time} = timed(fn -> FileParser.parse(path, Path.extname(path)) end)
    chunk_count = text |> Chunker.chunk() |> length()
    size_kb = div(File.stat!(path).size, 1024)

    info("\nFile: #{Path.basename(path)} (#{size_kb} KB)")
    info("  Text extracted: #{div(String.length(text), 1000)}K chars in #{parse_time}ms")
    info("  Chunks produced: #{chunk_count} (chunk_size=#{chunker_config(:chunk_size)})")

    {{:ok, doc}, ingest_time} = timed(fn -> Store.ingest_document(title, text) end)
    info("  Full ingestion: #{ingest_time}ms")
    info("  Per-chunk avg: #{div(ingest_time, max(chunk_count, 1))}ms")

    doc.id
  end

  defp benchmark_search do
    header("SEARCH BENCHMARK")

    for query <- @queries do
      info("\nQuery: \"#{query}\"")

      Cache.invalidate_all()
      {results, cold_time} = timed(fn -> Search.hybrid_search(query, limit: 5) end)
      info("  Cold search: #{cold_time}ms (#{length(results)} results)")

      {_results, warm_time} = timed(fn -> Search.hybrid_search(query, limit: 5) end)
      info("  Warm search: #{warm_time}ms (cached)")

      case results do
        [top | _] ->
          preview = top.chunk_text |> String.slice(0, 120) |> String.replace(~r/\s+/, " ")
          info("  Top result: [#{top.document_title}] #{preview}...")
          info("  Relevance: #{Float.round(top.rrf_score * 1000, 1)} RRF score")

        [] ->
          info("  No results found")
      end
    end
  end

  defp search_quality_check do
    header("SEARCH QUALITY CHECK")

    query = hd(@queries)
    Cache.invalidate_all()
    results = Search.hybrid_search(query, limit: 5, per_document_limit: 3)

    info("Query: \"#{query}\"")
    info("Results returned: #{length(results)}\n")

    for {result, i} <- Enum.with_index(results, 1) do
      text = result.chunk_text |> String.replace(~r/\s+/, " ") |> String.trim()
      info("  ##{i} [#{result.document_title}] (#{String.length(text)} chars)")
      info("     #{String.slice(text, 0, 200)}")
      info("     RRF: #{Float.round(result.rrf_score * 1000, 2)}")
      info("")
    end
  end

  defp system_stats do
    header("SYSTEM STATS")

    avg_chunk_size =
      Repo.one(from(c in Chunk, select: type(avg(fragment("length(?)", c.chunk_text)), :float))) ||
        0

    info("Documents: #{length(Store.list_documents())}")
    info("Total chunks: #{Repo.aggregate(Chunk, :count)}")
    info("Avg chunk size: #{round(avg_chunk_size)} chars")

    info("Chunk config: size=#{chunker_config(:chunk_size)}, overlap=#{chunker_config(:overlap)}")
  end

  defp chunker_config(key) do
    Application.get_env(:ex_semantic_search, Chunker, [])[key]
  end

  defp timed(fun) do
    {time_us, result} = :timer.tc(fun)
    {result, div(time_us, 1000)}
  end

  defp header(text) do
    line = String.duplicate("=", 50)
    info("\n#{line}\n  #{text}\n#{line}\n")
  end

  defp info(text), do: Mix.shell().info(text)
end
