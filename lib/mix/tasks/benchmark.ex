defmodule Mix.Tasks.Benchmark do
  @moduledoc """
  Times ingestion and search with the sample 10-K filings in `test/data`.

  Runs in the test environment, so it never touches your library, and
  deletes the documents it added afterwards. For search *quality*, use
  `mix search.eval`.

  Usage: mix benchmark
  """
  use Mix.Task

  alias ExSemanticSearch.{Cache, CLI, Search, Store}

  @shortdoc "Benchmark ingestion and search speed"

  @files [{"Google 10-K", "goog-10-k.pdf"}, {"Meta 10-K", "meta-10-k.md"}]

  @queries [
    "What was the cash flow for 2024?",
    "revenue growth year over year",
    "employee headcount and hiring",
    "artificial intelligence investments",
    "risk factors and legal proceedings"
  ]

  @impl true
  def run(_args) do
    # A database of its own: never the test database or your library
    ExSemanticSearch.CLI.use_scratch_database("ex_semantic_search_eval")
    Mix.Task.run("ecto.create", ["--quiet"])
    Mix.Task.run("ecto.migrate", ["--quiet"])
    CLI.start_app()
    Cache.invalidate_all()

    data_dir = Path.join(File.cwd!(), "test/data")

    for {_title, file} <- @files, not File.exists?(Path.join(data_dir, file)) do
      Mix.raise(
        "test/data/#{file} is missing. Third-party documents aren't in the repository; " <>
          "test/data/SOURCES.md says where to download them."
      )
    end

    header("INGESTION")
    doc_ids = Enum.map(@files, fn {title, file} -> ingest(title, Path.join(data_dir, file)) end)

    try do
      header("SEARCH")
      Enum.each(@queries, &benchmark_query/1)
    after
      Enum.each(doc_ids, &Store.delete_document/1)
      Cache.invalidate_all()
    end
  end

  defp ingest(title, path) do
    {us, result} =
      :timer.tc(fn ->
        Store.create_from_file(path, Path.basename(path),
          title: "[benchmark] " <> title,
          source: "import",
          process: :sync
        )
      end)

    {:ok, doc} =
      case result do
        {:error, {:duplicate, existing}} -> Store.process(existing)
        other -> other
      end

    secs = us / 1_000_000

    info(
      "#{Path.basename(path)}: #{doc.chunk_count} chunks in #{CLI.duration(secs)} " <>
        "(#{Float.round(doc.chunk_count / secs, 1)} chunks/s)"
    )

    doc.id
  end

  defp benchmark_query(query) do
    Cache.invalidate_all()
    %{results: results, ms: cold} = Search.search(query, limit: 5)
    %{ms: warm} = Search.search(query, limit: 5)
    info("\n\"#{query}\": cold #{cold} ms, cached #{warm} ms")

    case results do
      [top | _] ->
        preview = top.chunk_text |> String.slice(0, 110) |> String.replace(~r/\s+/, " ")
        info("  top: [#{top.document_title}] #{preview}…")

      [] ->
        info("  no results")
    end
  end

  defp header(text), do: info("\n== #{text} ==")
  defp info(text), do: Mix.shell().info(text)
end
