defmodule Mix.Tasks.Search.Reindex do
  @moduledoc """
  Rebuilds documents from their stored original files: parses, chunks and
  embeds them again with the current settings. Run it after changing the
  embedding model or chunk settings.

  By default only documents that need it (status `needs_reindex`, `queued`
  or `failed`) are processed; `--all` rebuilds everything.

  Documents ingested before original files were kept are re-embedded from
  their existing chunks.

  ## Usage

      mix search.reindex
      mix search.reindex --all
      mix search.reindex --id 42

  """
  use Mix.Task

  import Ecto.Query, only: [from: 2]
  alias ExSemanticSearch.{CLI, Repo, Store}
  alias ExSemanticSearch.Schemas.Document

  @shortdoc "Re-index documents from their original files"

  @impl true
  def run(args) do
    {opts, _} = OptionParser.parse!(args, strict: [all: :boolean, id: :integer])
    CLI.start_app()

    docs =
      cond do
        id = opts[:id] ->
          [Store.get_document!(id)]

        opts[:all] ->
          Repo.all(from(d in Document, order_by: d.id))

        true ->
          Repo.all(
            from(d in Document,
              where: d.status in ["needs_reindex", "queued", "failed"],
              order_by: d.id
            )
          )
      end

    total = length(docs)
    if total == 0, do: Mix.shell().info("Nothing to re-index.")

    docs
    |> Enum.with_index(1)
    |> Enum.each(fn {doc, i} ->
      started = System.monotonic_time(:millisecond)

      case Store.process(doc) do
        {:ok, doc} ->
          secs = (System.monotonic_time(:millisecond) - started) / 1000

          Mix.shell().info(
            "[#{i}/#{total}] #{doc.title}: #{doc.chunk_count} chunks in #{CLI.duration(secs)}"
          )

        {:error, {:permanent, message}} ->
          Mix.shell().error("[#{i}/#{total}] #{doc.title}: FAILED - #{message}")

        {:error, reason} ->
          Mix.shell().error("[#{i}/#{total}] #{doc.title}: FAILED - #{inspect(reason)}")
      end
    end)
  end
end
