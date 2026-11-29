defmodule Mix.Tasks.Reembed do
  @moduledoc """
  Re-embeds all existing chunks using the currently configured embedding model.
  Run this after changing the embedding model.

  Usage: mix reembed
  """
  use Mix.Task

  import Ecto.Query, only: [from: 2]

  alias ExSemanticSearch.{Cache, Embed, Repo}
  alias ExSemanticSearch.Schemas.Chunk

  @shortdoc "Re-embed all chunks with the current model"

  @write_batch_size 100

  @impl true
  def run(_args) do
    Mix.Task.run("app.start")

    chunks = Repo.all(from(c in Chunk, select: {c.id, c.chunk_text}))
    total = length(chunks)

    if total == 0 do
      Mix.shell().info("No chunks to re-embed.")
    else
      Mix.shell().info("Re-embedding #{total} chunks...")

      # Embed all chunks at once — keeps the Nx.Serving constantly saturated
      texts = Enum.map(chunks, fn {_id, text} -> text end)

      embeddings = Embed.embed_documents!(texts, progress_fn: &report_progress/1)

      # Batch DB updates — one transaction per batch instead of one per chunk
      Mix.shell().info("Writing embeddings to database...")

      chunks
      |> Enum.zip(embeddings)
      |> Enum.chunk_every(@write_batch_size)
      |> Enum.each(&write_batch/1)

      Cache.invalidate_all()
      Mix.shell().info("Re-embedding complete. Cache invalidated.")
    end
  end

  defp report_progress({done, total}) do
    if rem(done, 32) == 0 or done == total do
      Mix.shell().info("  Embedded #{done}/#{total} chunks")
    end
  end

  defp write_batch(batch) do
    Repo.transact(fn ->
      for {{id, _text}, embedding} <- batch do
        Repo.update_all(from(c in Chunk, where: c.id == ^id), set: [embedding: embedding])
      end

      {:ok, length(batch)}
    end)
  end
end
