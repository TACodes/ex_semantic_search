defmodule ExSemanticSearch.Store do
  @moduledoc """
  Document lifecycle: creating documents from uploads or pasted text,
  processing them (parse, chunk, embed, store), re-indexing, editing and
  deleting.

  Creating a document stores the original file and queues an
  `ExSemanticSearch.Workers.IngestWorker` job, so processing survives a
  closed browser tab or an app restart. Changes are broadcast on the
  `"documents"` PubSub topic (see `subscribe/0`):

    * `{:document_changed, document}`
    * `{:document_deleted, document_id}`
    * `{:ingest_progress, document_id, done, total}`

  """

  import Ecto.Query, only: [from: 2]
  require Logger

  alias ExSemanticSearch.{Cache, Chunker, Embed, FileParser, Repo, Storage}
  alias ExSemanticSearch.Schemas.{Chunk, Document}
  alias ExSemanticSearch.Workers.IngestWorker

  @topic "documents"
  # Chunks are embedded in batches so a transient failure only retries one batch
  @embed_batch_size 64
  @embed_retry_delay_ms 1_000
  # Stay well under PostgreSQL's 65,535 bind-parameter limit per insert
  @insert_batch_size 1_000

  # --- PubSub -----------------------------------------------------------------

  @doc "Subscribes the caller to document changes."
  @spec subscribe() :: :ok | {:error, term()}
  def subscribe, do: Phoenix.PubSub.subscribe(ExSemanticSearch.PubSub, @topic)

  defp broadcast(message), do: Phoenix.PubSub.broadcast(ExSemanticSearch.PubSub, @topic, message)

  # --- Queries ----------------------------------------------------------------

  @doc "All documents, newest first. Option `:tag` filters by tag."
  @spec list_documents(keyword()) :: [Document.t()]
  def list_documents(opts \\ []) do
    query = from(d in Document, order_by: [desc: d.inserted_at, desc: d.id])

    query =
      case Keyword.get(opts, :tag) do
        nil -> query
        tag -> from(d in query, where: ^tag in d.tags)
      end

    Repo.all(query)
  end

  @spec get_document(integer()) :: Document.t() | nil
  def get_document(id), do: Repo.get(Document, id)

  @spec get_document!(integer()) :: Document.t()
  def get_document!(id), do: Repo.get!(Document, id)

  @doc "All tags in use, alphabetically."
  @spec list_tags() :: [String.t()]
  def list_tags do
    Repo.all(from(d in Document, select: fragment("DISTINCT unnest(?)", d.tags)))
    |> Enum.sort()
  end

  @doc "Number of documents per status."
  @spec status_counts() :: %{String.t() => non_neg_integer()}
  def status_counts do
    Repo.all(from(d in Document, group_by: d.status, select: {d.status, count(d.id)}))
    |> Map.new()
  end

  # --- Creating ---------------------------------------------------------------

  @doc """
  Creates a document from a file on disk (e.g. an upload) and queues it for
  processing. The file is validated and copied into storage; parsing happens
  in the background.

  ## Options

    * `:title` - defaults to the filename without extension
    * `:tags` - list of tags
    * `:source` - `"upload"` (default) or `"import"`
    * `:process` - `:async` (default, queue a job), `:sync` (process now)
      or `:none`

  Returns `{:error, {:duplicate, document}}` if the same file is already in
  the library.
  """
  @spec create_from_file(String.t(), String.t(), keyword()) ::
          {:ok, Document.t()} | {:error, {:duplicate, Document.t()} | String.t()}
  def create_from_file(path, filename, opts \\ []) do
    ext = FileParser.extension(filename)

    with :ok <- FileParser.validate(path, ext),
         :ok <- check_duplicate(Storage.sha256_file(path)),
         {:ok, stored} <- Storage.put_file(path, ext) do
      title = Keyword.get(opts, :title) || Path.rootname(Path.basename(filename))
      insert(title, filename, ext, stored, Keyword.put_new(opts, :source, "upload"))
    end
  end

  @doc """
  Creates a document from pasted text and queues it for processing. Accepts
  the options of `create_from_file/3` except `:title`.
  """
  @spec create_from_text(String.t(), String.t(), keyword()) ::
          {:ok, Document.t()} | {:error, {:duplicate, Document.t()} | String.t()}
  def create_from_text(title, text, opts \\ []) do
    title = String.trim(title)
    text = String.trim(text)

    if title == "" or text == "" do
      {:error, "Title and content are required."}
    else
      with :ok <- FileParser.validate_length(text),
           :ok <- check_duplicate(Storage.sha256(text)),
           {:ok, stored} <- Storage.put_binary(text, ".txt") do
        filename = filename_for(title) <> ".txt"
        insert(title, filename, ".txt", stored, Keyword.put_new(opts, :source, "paste"))
      end
    end
  end

  @doc """
  Creates a document from text and processes it immediately. Convenient for
  scripts and tests; the app itself uses `create_from_text/3`.
  """
  @spec ingest_document(String.t(), String.t(), keyword()) ::
          {:ok, Document.t()} | {:error, term()}
  def ingest_document(title, text, opts \\ []) do
    create_from_text(title, text, Keyword.put(opts, :process, :sync))
  end

  defp check_duplicate(sha) do
    case Repo.get_by(Document, sha256: sha) do
      nil -> :ok
      doc -> {:error, {:duplicate, doc}}
    end
  end

  defp insert(title, filename, ext, stored, opts) do
    attrs = %{
      title: title,
      source: Keyword.fetch!(opts, :source),
      filename: filename,
      content_type: FileParser.content_type(ext),
      byte_size: stored.byte_size,
      sha256: stored.sha256,
      storage_key: stored.key,
      status: "queued",
      tags: Keyword.get(opts, :tags, [])
    }

    case %Document{} |> Document.changeset(attrs) |> Repo.insert() do
      {:ok, doc} ->
        broadcast({:document_changed, doc})
        after_create(doc, Keyword.get(opts, :process, :async))

      {:error, changeset} ->
        # Lost a race with an identical upload: report it as a duplicate
        if Keyword.has_key?(changeset.errors, :sha256),
          do: {:error, {:duplicate, Repo.get_by!(Document, sha256: stored.sha256)}},
          else: {:error, format_errors(changeset)}
    end
  end

  defp after_create(doc, :async) do
    {:ok, _job} = IngestWorker.enqueue(doc.id)
    {:ok, doc}
  end

  defp after_create(doc, :sync), do: process(doc)
  defp after_create(doc, :none), do: {:ok, doc}

  defp filename_for(title) do
    case title |> String.replace(~r/[^\p{L}\p{N}]+/u, "-") |> String.trim("-") do
      "" -> "document"
      slug -> String.slice(slug, 0, 80)
    end
  end

  # --- Processing ---------------------------------------------------------------

  @doc """
  Parses, chunks and embeds a document and replaces its chunks, in one
  transaction, so searches see either the old or the new version.

  Documents indexed before original files were kept (no `storage_key`) are
  re-embedded from their existing chunks instead.

  Returns `{:error, {:permanent, message}}` for problems retrying won't fix
  (unreadable file, no text).
  """
  @spec process(Document.t()) :: {:ok, Document.t()} | {:error, term()}
  def process(%Document{} = doc) do
    doc = set_status(doc, "processing", nil)

    case build_chunks(doc) do
      {:ok, chunks, parsed} ->
        texts = Enum.map(chunks, & &1.embed_text)
        embeddings = embed_all(doc.id, texts)
        replace_chunks(doc, chunks, embeddings, parsed)

      {:error, message} ->
        mark_failed(doc, message)
        {:error, {:permanent, message}}
    end
  end

  defp build_chunks(%Document{storage_key: nil} = doc) do
    # Legacy document: no original file, re-embed the stored chunk texts
    chunks =
      Repo.all(
        from(c in Chunk,
          where: c.document_id == ^doc.id,
          order_by: [asc: c.chunk_index, asc: c.id],
          select: map(c, [:chunk_text, :chunk_index, :heading, :page_start, :page_end])
        )
      )
      |> Enum.with_index(fn c, i ->
        %{
          text: c.chunk_text,
          embed_text: Chunker.embed_text(doc.title, c.heading, c.chunk_text),
          heading: c.heading,
          page_start: c.page_start,
          page_end: c.page_end,
          chunk_index: i,
          token_count: nil
        }
      end)

    if chunks == [],
      do:
        {:error, "The original file of this document is not available; please upload it again."},
      else: {:ok, chunks, %{page_count: doc.page_count, metadata: %{}}}
  end

  defp build_chunks(doc) do
    path = Storage.path(doc.storage_key)

    with true <-
           File.regular?(path) || {:error, "The stored file is missing; please upload it again."},
         {:ok, parsed} <- FileParser.parse(path, Path.extname(doc.storage_key)) do
      chunks =
        Chunker.chunk_blocks(parsed.blocks,
          title: doc.title,
          token_counter: &Embed.count_tokens/1,
          max_tokens: Embed.chunk_token_limit()
        )

      if chunks == [],
        do: {:error, "File produced no extractable text."},
        else: {:ok, chunks, parsed}
    end
  end

  defp embed_all(doc_id, texts) do
    total = length(texts)
    broadcast({:ingest_progress, doc_id, 0, total})

    texts
    |> Enum.chunk_every(@embed_batch_size)
    |> Enum.with_index()
    |> Enum.flat_map(fn {batch, batch_index} ->
      progress = progress_reporter(doc_id, batch_index * @embed_batch_size, total)
      embed_with_retry(batch, batch_index, progress_fn: progress)
    end)
  end

  # Turns per-batch progress into document-wide progress, every 8 chunks
  defp progress_reporter(doc_id, offset, total) do
    fn {done_in_batch, _batch_total} ->
      done = offset + done_in_batch

      if done == total or rem(done, 8) == 0,
        do: broadcast({:ingest_progress, doc_id, done, total})
    end
  end

  # Retries a failed batch once, so a single transient failure doesn't
  # discard the work done so far.
  defp embed_with_retry(batch, batch_index, opts) do
    Embed.embed_documents!(batch, opts)
  rescue
    e ->
      Logger.warning(
        "Embedding batch #{batch_index} failed, retrying in #{@embed_retry_delay_ms}ms: " <>
          Exception.message(e)
      )

      Process.sleep(@embed_retry_delay_ms)
      Embed.embed_documents!(batch, opts)
  end

  defp replace_chunks(doc, chunks, embeddings, parsed) do
    now = NaiveDateTime.truncate(NaiveDateTime.utc_now(), :second)

    entries =
      Enum.zip_with(chunks, embeddings, fn chunk, embedding ->
        %{
          document_id: doc.id,
          chunk_text: chunk.text,
          chunk_meta: %{},
          chunk_index: chunk.chunk_index,
          heading: chunk.heading,
          page_start: chunk.page_start,
          page_end: chunk.page_end,
          token_count: chunk.token_count,
          embedding: embedding,
          inserted_at: now,
          updated_at: now
        }
      end)

    result =
      Repo.transact(fn ->
        Repo.delete_all(from(c in Chunk, where: c.document_id == ^doc.id))

        entries
        |> Enum.chunk_every(@insert_batch_size)
        |> Enum.each(&Repo.insert_all(Chunk, &1))

        doc
        |> Ecto.Changeset.change(%{
          status: "ready",
          error: nil,
          chunk_count: length(entries),
          page_count: parsed.page_count,
          meta: Map.merge(doc.meta || %{}, stringify(parsed.metadata)),
          indexed_at: DateTime.utc_now(:second)
        })
        |> Repo.update()
      end)

    with {:ok, doc} <- result do
      Logger.info("Document indexed id=#{doc.id} chunks=#{length(entries)}")
      Cache.invalidate_results()
      broadcast({:document_changed, doc})
      {:ok, doc}
    end
  end

  defp stringify(map), do: Map.new(map, fn {k, v} -> {to_string(k), v} end)

  @doc "Marks a document as failed with a message the user can act on."
  @spec mark_failed(Document.t(), String.t()) :: Document.t()
  def mark_failed(doc, message), do: set_status(doc, "failed", message)

  defp set_status(doc, status, error) do
    {:ok, doc} =
      doc |> Ecto.Changeset.change(%{status: status, error: error}) |> Repo.update()

    broadcast({:document_changed, doc})
    doc
  end

  # --- Editing ------------------------------------------------------------------

  @doc """
  Updates a document's title and tags. A new title changes the context the
  chunks were embedded with, so the document is queued for re-indexing.
  """
  @spec update_document(Document.t(), map()) :: {:ok, Document.t()} | {:error, Ecto.Changeset.t()}
  def update_document(doc, attrs) do
    changeset = Document.edit_changeset(doc, attrs)

    with {:ok, updated} <- Repo.update(changeset) do
      Cache.invalidate_results()

      if Ecto.Changeset.changed?(changeset, :title) and updated.status == "ready" do
        reindex(updated)
      else
        broadcast({:document_changed, updated})
        {:ok, updated}
      end
    end
  end

  @doc "Queues a document to be processed again (after a failure, or to pick up improvements)."
  @spec reindex(Document.t()) :: {:ok, Document.t()}
  def reindex(doc) do
    doc = set_status(doc, "queued", nil)
    {:ok, _job} = IngestWorker.enqueue(doc.id)
    {:ok, doc}
  end

  @doc "Deletes a document, its chunks and its stored file."
  @spec delete_document(integer()) :: {:ok, Document.t()} | {:error, :not_found}
  def delete_document(id) when is_integer(id) do
    case Repo.get(Document, id) do
      nil ->
        {:error, :not_found}

      doc ->
        Logger.info("Deleting document id=#{id}")
        {:ok, doc} = Repo.delete(doc)
        Storage.delete(doc.storage_key)
        Cache.invalidate_results()
        broadcast({:document_deleted, doc.id})
        {:ok, doc}
    end
  end

  defp format_errors(changeset) do
    changeset
    |> Ecto.Changeset.traverse_errors(fn {msg, opts} ->
      Regex.replace(~r"%{(\w+)}", msg, fn _, key ->
        opts |> Keyword.get(String.to_existing_atom(key), key) |> to_string()
      end)
    end)
    |> Enum.map_join("; ", fn {field, messages} -> "#{field} #{Enum.join(messages, ", ")}" end)
  end
end
