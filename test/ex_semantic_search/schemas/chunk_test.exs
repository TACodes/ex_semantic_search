defmodule ExSemanticSearch.Schemas.ChunkTest do
  use ExSemanticSearch.DataCase

  alias ExSemanticSearch.Schemas.{Chunk, Document}

  @embedding List.duplicate(0.0, 384)

  describe "changeset/2" do
    test "valid with text, embedding, and document" do
      changeset =
        Chunk.changeset(%Chunk{}, %{
          chunk_text: "Some text",
          chunk_meta: %{"chunk_index" => 0},
          embedding: @embedding,
          document_id: 1
        })

      assert changeset.valid?
      assert get_change(changeset, :chunk_meta) == %{"chunk_index" => 0}
    end

    test "requires chunk_text, embedding, and document_id" do
      changeset = Chunk.changeset(%Chunk{}, %{})

      refute changeset.valid?

      assert %{
               chunk_text: ["can't be blank"],
               embedding: ["can't be blank"],
               document_id: ["can't be blank"]
             } = errors_on(changeset)
    end

    test "reports a missing parent document as a changeset error" do
      changeset =
        Chunk.changeset(%Chunk{}, %{
          chunk_text: "Orphan",
          embedding: @embedding,
          document_id: -1
        })

      assert {:error, changeset} = Repo.insert(changeset)
      assert %{document: ["does not exist"]} = errors_on(changeset)
    end

    test "inserts when the parent document exists" do
      document = Repo.insert!(%Document{title: "Parent"})

      changeset =
        Chunk.changeset(%Chunk{}, %{
          chunk_text: "Child",
          embedding: @embedding,
          document_id: document.id
        })

      assert {:ok, %Chunk{}} = Repo.insert(changeset)
    end
  end
end
