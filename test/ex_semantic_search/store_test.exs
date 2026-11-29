defmodule ExSemanticSearch.StoreTest do
  use ExSemanticSearch.DataCase

  alias ExSemanticSearch.Schemas.{Chunk, Document}
  alias ExSemanticSearch.Store

  @test_data_dir Path.join([__DIR__, "..", "data"]) |> Path.expand()

  describe "insert_document_with_chunks/2" do
    test "inserts a document with chunks" do
      embedding = List.duplicate(0.0, 384)

      {:ok, doc} =
        Store.insert_document_with_chunks(
          %{title: "Test Doc"},
          [%{chunk_text: "Hello world", chunk_meta: %{}, embedding: embedding}]
        )

      assert doc.title == "Test Doc"
    end

    test "returns error changeset when title is missing" do
      embedding = List.duplicate(0.0, 384)

      {:error, changeset} =
        Store.insert_document_with_chunks(
          %{},
          [%{chunk_text: "Hello world", chunk_meta: %{}, embedding: embedding}]
        )

      assert %{title: ["can't be blank"]} = errors_on(changeset)
    end

    test "succeeds with empty chunks list" do
      {:ok, doc} = Store.insert_document_with_chunks(%{title: "Empty Doc"}, [])

      assert doc.title == "Empty Doc"
      assert Repo.all(from c in Chunk, where: c.document_id == ^doc.id) == []
    end
  end

  describe "ingest_document/3" do
    test "ingests a small text file through the full pipeline" do
      path = Path.join(@test_data_dir, "small-test.txt")
      {:ok, text} = File.read(path)

      {:ok, doc} = Store.ingest_document("Small Test", text)

      assert doc.title == "Small Test"
      assert Store.list_documents() |> length() == 1

      results =
        ExSemanticSearch.Search.hybrid_search("artificial intelligence machine learning",
          limit: 5
        )

      assert results != []
      assert hd(results).rrf_score > 0
    end
  end

  describe "list_documents/0" do
    test "returns documents ordered by inserted_at desc" do
      embedding = List.duplicate(0.0, 384)

      {:ok, _doc1} =
        Store.insert_document_with_chunks(%{title: "First"}, [
          %{chunk_text: "chunk", chunk_meta: %{}, embedding: embedding}
        ])

      {:ok, _doc2} =
        Store.insert_document_with_chunks(%{title: "Second"}, [
          %{chunk_text: "chunk", chunk_meta: %{}, embedding: embedding}
        ])

      docs = Store.list_documents()
      assert length(docs) == 2
      assert hd(docs).title == "Second"
    end
  end

  describe "delete_document/1" do
    test "deletes a document and its chunks" do
      embedding = List.duplicate(0.0, 384)

      {:ok, doc} =
        Store.insert_document_with_chunks(%{title: "To Delete"}, [
          %{chunk_text: "chunk", chunk_meta: %{}, embedding: embedding}
        ])

      assert {:ok, _} = Store.delete_document(doc.id)
      assert Store.list_documents() == []
    end

    test "returns error for non-existent document" do
      assert {:error, :not_found} = Store.delete_document(-1)
    end

    test "cascading delete removes associated chunks" do
      embedding = List.duplicate(0.0, 384)

      {:ok, doc} =
        Store.insert_document_with_chunks(%{title: "Cascade Test"}, [
          %{chunk_text: "chunk one", chunk_meta: %{}, embedding: embedding},
          %{chunk_text: "chunk two", chunk_meta: %{}, embedding: embedding}
        ])

      # Verify chunks exist
      chunks_before = Repo.all(from c in Chunk, where: c.document_id == ^doc.id)
      assert length(chunks_before) == 2

      # Delete document
      assert {:ok, _} = Store.delete_document(doc.id)

      # Verify chunks are gone
      chunks_after = Repo.all(from c in Chunk, where: c.document_id == ^doc.id)
      assert chunks_after == []

      # Verify document is gone
      assert Repo.get(Document, doc.id) == nil
    end
  end
end
