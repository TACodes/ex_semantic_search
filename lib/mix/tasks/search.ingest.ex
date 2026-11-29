defmodule Mix.Tasks.Search.Ingest do
  @moduledoc """
  Imports files into the library: a single file, or every supported file in
  a folder and its subfolders. Files already in the library (same content)
  are skipped.

  Files are processed here, one by one, with progress output; this works
  whether or not the web server is running.

  ## Usage

      mix search.ingest ~/Documents/contracts
      mix search.ingest report.pdf --tags "finance, 2024"

  """
  use Mix.Task

  alias ExSemanticSearch.{CLI, FileParser, Store}
  alias ExSemanticSearch.Schemas.Document

  @shortdoc "Import a file or folder of documents"

  @impl true
  def run(args) do
    {opts, paths} = OptionParser.parse!(args, strict: [tags: :string])
    if paths == [], do: Mix.raise("Usage: mix search.ingest PATH [PATH...] [--tags \"a, b\"]")

    files = Enum.flat_map(paths, &collect/1)
    if files == [], do: Mix.raise("No supported files found (#{supported()})")

    CLI.start_app()
    tags = Document.parse_tags(opts[:tags])
    total = length(files)
    Mix.shell().info("Importing #{total} file(s)...")

    counts =
      files
      |> Enum.with_index(1)
      |> Enum.reduce(%{ok: 0, duplicate: 0, failed: 0}, fn {path, i}, counts ->
        prefix = "[#{i}/#{total}] #{Path.relative_to_cwd(path)}"
        started = System.monotonic_time(:millisecond)

        case Store.create_from_file(path, Path.basename(path),
               tags: tags,
               source: "import",
               process: :sync
             ) do
          {:ok, doc} ->
            secs = (System.monotonic_time(:millisecond) - started) / 1000
            Mix.shell().info("#{prefix}: #{doc.chunk_count} chunks in #{CLI.duration(secs)}")
            Map.update!(counts, :ok, &(&1 + 1))

          {:error, {:duplicate, doc}} ->
            Mix.shell().info("#{prefix}: already in library as \"#{doc.title}\", skipped")
            Map.update!(counts, :duplicate, &(&1 + 1))

          {:error, {:permanent, message}} ->
            Mix.shell().error("#{prefix}: FAILED - #{message}")
            Map.update!(counts, :failed, &(&1 + 1))

          {:error, message} ->
            Mix.shell().error("#{prefix}: FAILED - #{inspect_error(message)}")
            Map.update!(counts, :failed, &(&1 + 1))
        end
      end)

    Mix.shell().info(
      "\nDone: #{counts.ok} imported, #{counts.duplicate} skipped as duplicates, " <>
        "#{counts.failed} failed."
    )
  end

  defp collect(path) do
    path = Path.expand(path)

    cond do
      File.dir?(path) ->
        Path.join(path, "**/*")
        |> Path.wildcard()
        |> Enum.filter(&(File.regular?(&1) and supported?(&1)))
        |> Enum.sort()

      File.regular?(path) ->
        if supported?(path),
          do: [path],
          else: Mix.raise("Unsupported file: #{path} (#{supported()})")

      true ->
        Mix.raise("Not found: #{path}")
    end
  end

  defp supported?(path), do: FileParser.extension(path) in FileParser.supported_extensions()
  defp supported, do: Enum.join(FileParser.supported_extensions(), ", ")

  defp inspect_error(message) when is_binary(message), do: message
  defp inspect_error(other), do: inspect(other)
end
