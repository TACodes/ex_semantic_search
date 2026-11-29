defmodule ExSemanticSearch.Store do
  @moduledoc """
  Document lifecycle: ingestion (chunk, embed, store) and management.

  Documents are chunked, embedded via `ExSemanticSearch.Embed`, and stored
  alongside pgvector embeddings. For search, see `ExSemanticSearch.Search`.
  """

  import Ecto.Query, only: [from: 2]
  require Logger
  alias ExSemanticSearch.Repo
  alias ExSemanticSearch.Schemas.{Chunk, Document}

  # Chunks are embedded in batches so a transient failure only retries one batch
  @embed_batch_size 64
  @embed_retry_delay_ms 1_000

  @doc """
  Insert a document and associated chunks (each chunk should contain :chunk_text and :embedding).
  Expects `chunks` as a list of maps like: [%{chunk_text: "...", chunk_meta: %{}, embedding: [...]}, ...]
  """
  @spec insert_document_with_chunks(map(), [map()]) ::
          {:ok, Document.t()} | {:error, Ecto.Changeset.t()}
  def insert_document_with_chunks(doc_attrs, chunks) when is_list(chunks) do
    Repo.transact(fn ->
      with {:ok, doc} <- %Document{} |> Document.changeset(doc_attrs) |> Repo.insert() do
        now = NaiveDateTime.truncate(NaiveDateTime.utc_now(), :second)
        Repo.insert_all(Chunk, Enum.map(chunks, &chunk_entry(&1, doc.id, now)))
        {:ok, doc}
      end
    end)
  end

  @doc """
  Chunks text, embeds all chunks, and stores the document.
  Embedding runs outside the transaction to avoid holding a DB connection during slow ML inference.

  ## Options

  Accepts chunker options (`:chunk_size`, `:overlap`) plus:

    * `:progress_fn` - a function called after each chunk is embedded with `{chunks_done, total_chunks}`

  """
  @spec ingest_document(String.t(), String.t(), keyword()) ::
          {:ok, Document.t()} | {:error, Ecto.Changeset.t()}
  def ingest_document(title, text, opts \\ []) do
    Logger.debug("Ingesting document title=#{inspect(title)} text_length=#{String.length(text)}")
    {progress_fn, chunker_opts} = Keyword.pop(opts, :progress_fn)
    chunks_with_meta = ExSemanticSearch.Chunker.chunk_with_metadata(text, chunker_opts)

    # Embed outside the transaction so no DB connection is held during inference
    chunk_texts = Enum.map(chunks_with_meta, &elem(&1, 0))
    total = length(chunk_texts)

    embeddings =
      chunk_texts
      |> Enum.chunk_every(@embed_batch_size)
      |> Enum.with_index()
      |> Enum.flat_map(fn {batch, batch_idx} ->
        embed_with_retry(batch, batch_idx, batch_progress_opts(progress_fn, batch_idx, total))
      end)

    chunks =
      Enum.zip_with(chunks_with_meta, embeddings, fn {chunk_text, meta}, embedding ->
        %{chunk_text: chunk_text, chunk_meta: meta, embedding: embedding}
      end)

    with {:ok, doc} <- insert_document_with_chunks(%{title: title}, chunks) do
      Logger.info("Document ingested id=#{doc.id} chunks=#{length(chunks)}")
      ExSemanticSearch.Cache.invalidate_results()
      {:ok, doc}
    end
  end

  @doc """
  Returns all documents ordered by most recently created.
  """
  @spec list_documents() :: [Document.t()]
  def list_documents do
    Repo.all(from d in Document, order_by: [desc: d.inserted_at, desc: d.id])
  end

  @doc """
  Deletes a document by id. Cascading delete removes associated chunks.
  """
  @spec delete_document(integer()) ::
          {:ok, Document.t()} | {:error, :not_found} | {:error, Ecto.Changeset.t()}
  def delete_document(id) when is_integer(id) do
    Logger.info("Deleting document id=#{id}")

    case Repo.get(Document, id) do
      nil ->
        {:error, :not_found}

      doc ->
        with {:ok, doc} <- Repo.delete(doc) do
          ExSemanticSearch.Cache.invalidate_results()
          {:ok, doc}
        end
    end
  end

  defp chunk_entry(chunk_attrs, document_id, now) do
    %{
      document_id: document_id,
      chunk_text: chunk_attrs.chunk_text,
      chunk_meta: chunk_attrs[:chunk_meta] || %{},
      embedding: chunk_attrs.embedding,
      inserted_at: now,
      updated_at: now
    }
  end

  # Translates per-batch progress into document-wide progress
  defp batch_progress_opts(nil, _batch_idx, _total), do: []

  defp batch_progress_opts(progress_fn, batch_idx, total) do
    [
      progress_fn: fn {done, _batch_total} ->
        progress_fn.({batch_idx * @embed_batch_size + done, total})
      end
    ]
  end

  # Retries a failed batch once before giving up, so a single transient
  # embedding failure doesn't discard all the work done so far.
  defp embed_with_retry(batch, batch_idx, embed_opts) do
    ExSemanticSearch.Embed.embed_documents!(batch, embed_opts)
  rescue
    e ->
      Logger.warning(
        "Embedding batch #{batch_idx} failed, retrying in #{@embed_retry_delay_ms}ms: " <>
          Exception.message(e)
      )

      Process.sleep(@embed_retry_delay_ms)

      try do
        ExSemanticSearch.Embed.embed_documents!(batch, embed_opts)
      rescue
        e ->
          reraise "Embedding failed after retry for batch #{batch_idx}: #{Exception.message(e)}",
                  __STACKTRACE__
      end
  end
end
