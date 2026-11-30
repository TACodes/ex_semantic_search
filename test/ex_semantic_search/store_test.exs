defmodule ExSemanticSearch.StoreTest do
  use ExSemanticSearch.DataCase
  use Oban.Testing, repo: ExSemanticSearch.Repo

  alias ExSemanticSearch.{Embed, Storage, Store}
  alias ExSemanticSearch.Schemas.{Chunk, Document}
  alias ExSemanticSearch.Workers.IngestWorker

  @data Path.join([__DIR__, "..", "data"]) |> Path.expand()

  defp chunks_of(doc) do
    Repo.all(from c in Chunk, where: c.document_id == ^doc.id, order_by: c.chunk_index)
  end

  describe "create_from_text/3" do
    test "stores the text and queues it for processing" do
      assert {:ok, doc} = Store.create_from_text("Notes", "Some meeting notes.", tags: ["Work "])

      assert doc.status == "queued"
      assert doc.source == "paste"
      assert doc.filename == "Notes.txt"
      assert doc.tags == ["work"]
      assert File.read!(Storage.path(doc.storage_key)) == "Some meeting notes."
      assert_enqueued(worker: IngestWorker, args: %{document_id: doc.id})
    end

    test "requires a title and content" do
      assert {:error, "Title and content are required."} = Store.create_from_text("", "text")
      assert {:error, "Title and content are required."} = Store.create_from_text("Title", "  ")
    end

    test "detects the same text added twice" do
      {:ok, first} = Store.create_from_text("First", "Identical content.")

      assert {:error, {:duplicate, %{id: id}}} =
               Store.create_from_text("Second", "Identical content.")

      assert id == first.id
    end
  end

  describe "create_from_file/3" do
    test "validates, stores and queues a file" do
      path = Path.join(@data, "small-test.txt")

      assert {:ok, doc} = Store.create_from_file(path, "small-test.txt")
      assert doc.title == "small-test"
      assert doc.content_type == "text/plain"
      assert doc.byte_size == File.stat!(path).size
      assert doc.sha256 == Storage.sha256_file(path)
      assert Storage.exists?(doc.storage_key)
      assert_enqueued(worker: IngestWorker, args: %{document_id: doc.id})
    end

    test "rejects files that don't match their extension, without storing them" do
      path = Path.join(System.tmp_dir!(), "fake-#{System.unique_integer([:positive])}.pdf")
      File.write!(path, "not a pdf")
      on_exit(fn -> File.rm(path) end)

      assert {:error, message} = Store.create_from_file(path, "report.pdf")
      assert message =~ "does not match"
      assert Repo.aggregate(Document, :count) == 0
    end

    test "detects a file that is already in the library" do
      path = Path.join(@data, "small-test.txt")
      {:ok, doc} = Store.create_from_file(path, "small-test.txt")

      assert {:error, {:duplicate, %{id: id}}} = Store.create_from_file(path, "copy.txt")
      assert id == doc.id
    end
  end

  describe "process/1" do
    test "chunks and embeds a document with page numbers" do
      clause =
        "The supplier delivers the goods on the agreed dates and keeps records of each delivery."

      path =
        ExSemanticSearch.TestPDF.write!(
          for page <- 1..4, do: "Part #{page}\n\n" <> String.duplicate(clause <> " ", 20)
        )

      on_exit(fn -> File.rm(path) end)

      {:ok, doc} =
        Store.create_from_file(path, "contract.pdf", title: "Supply Agreement", process: :sync)

      assert doc.status == "ready"
      assert doc.page_count == 4
      assert doc.indexed_at

      chunks = chunks_of(doc)
      assert length(chunks) == doc.chunk_count and length(chunks) > 1
      assert Enum.map(chunks, & &1.chunk_index) == Enum.to_list(0..(length(chunks) - 1))
      assert Enum.all?(chunks, &(&1.page_start in 1..4 and &1.page_end >= &1.page_start))

      assert Enum.all?(
               chunks,
               &(length(&1.embedding |> Pgvector.to_list()) == Embed.dimensions())
             )

      assert Enum.all?(chunks, &(&1.token_count <= Embed.chunk_token_limit()))
    end

    test "replaces the previous chunks when re-processed" do
      {:ok, doc} = Store.ingest_document("Doc", "First version of the text.")
      [old] = chunks_of(doc)

      {:ok, doc} = Store.process(doc)
      [new] = chunks_of(doc)

      assert new.id != old.id
      assert doc.chunk_count == 1
    end

    test "marks a document failed when its file is missing" do
      {:ok, doc} = Store.create_from_text("Gone", "Some text.", process: :none)
      Storage.delete(doc.storage_key)

      assert {:error, {:permanent, message}} = Store.process(doc)
      assert message =~ "stored file is missing"
      assert %{status: "failed", error: ^message} = Store.get_document(doc.id)
    end

    test "re-embeds documents indexed before original files were kept" do
      {:ok, doc} = Store.ingest_document("Legacy", "Legacy text about invoices.")

      doc =
        doc
        |> Ecto.Changeset.change(storage_key: nil, status: "needs_reindex")
        |> Repo.update!()

      Repo.update_all(from(c in Chunk, where: c.document_id == ^doc.id), set: [embedding: nil])

      assert {:ok, %{status: "ready"}} = Store.process(doc)
      assert [%{chunk_text: "Legacy text about invoices.", embedding: embedding}] = chunks_of(doc)
      assert embedding
    end

    test "broadcasts status changes and progress" do
      Store.subscribe()
      {:ok, doc} = Store.create_from_text("Live", "Text to watch.", process: :none)
      id = doc.id

      Store.process(doc)

      assert_received {:document_changed, %{id: ^id, status: "processing"}}
      assert_received {:ingest_progress, ^id, 1, 1}
      assert_received {:document_changed, %{id: ^id, status: "ready"}}
    end
  end

  describe "IngestWorker" do
    test "processes a queued document" do
      {:ok, doc} = Store.create_from_text("Queued", "Text processed in the background.")

      assert :ok = perform_job(IngestWorker, %{document_id: doc.id})
      assert %{status: "ready", chunk_count: 1} = Store.get_document(doc.id)
    end

    test "cancels the job for a deleted document" do
      assert {:cancel, _} = perform_job(IngestWorker, %{document_id: -1})
    end

    test "cancels without retrying when the file can't be read" do
      {:ok, doc} = Store.create_from_text("Broken", "Text.", process: :none)
      Storage.delete(doc.storage_key)

      assert {:cancel, message} = perform_job(IngestWorker, %{document_id: doc.id})
      assert message =~ "missing"
    end
  end

  describe "editing" do
    test "update_document/2 changes tags without re-indexing" do
      {:ok, doc} = Store.ingest_document("Doc", "Text.")

      assert {:ok, doc} = Store.update_document(doc, %{tags: ["Finance", "finance", " 2024 "]})
      assert doc.tags == ["finance", "2024"]
      assert doc.status == "ready"
      refute_enqueued(worker: IngestWorker)
    end

    test "a new title re-indexes the document, since titles are embedded" do
      {:ok, doc} = Store.ingest_document("Old title", "Text.")

      assert {:ok, doc} = Store.update_document(doc, %{title: "New title"})
      assert doc.status == "queued"
      assert_enqueued(worker: IngestWorker, args: %{document_id: doc.id})
    end

    test "rejects an empty title" do
      {:ok, doc} = Store.ingest_document("Doc", "Text.")
      assert {:error, changeset} = Store.update_document(doc, %{title: "  "})
      assert %{title: [_]} = errors_on(changeset)
    end

    test "list_tags/0 and filtering by tag" do
      {:ok, _} = Store.create_from_text("A", "Alpha.", tags: ["contracts"])
      {:ok, _} = Store.create_from_text("B", "Beta.", tags: ["contracts", "2024"])

      assert Store.list_tags() == ["2024", "contracts"]
      assert ["B"] = Store.list_documents(tag: "2024") |> Enum.map(& &1.title)
    end
  end

  describe "delete_document/1" do
    test "deletes the document, its chunks and its stored file" do
      {:ok, doc} = Store.ingest_document("To delete", "Some text.")
      path = Storage.path(doc.storage_key)
      assert File.exists?(path)

      assert {:ok, _} = Store.delete_document(doc.id)
      assert Repo.get(Document, doc.id) == nil
      assert chunks_of(doc) == []
      refute File.exists?(path)
    end

    test "returns an error for a missing document" do
      assert {:error, :not_found} = Store.delete_document(-1)
    end
  end

  test "list_documents/0 returns the newest first" do
    {:ok, _} = Store.create_from_text("First", "One.")
    {:ok, _} = Store.create_from_text("Second", "Two.")

    assert ["Second", "First"] = Enum.map(Store.list_documents(), & &1.title)
  end
end
