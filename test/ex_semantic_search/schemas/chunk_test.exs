defmodule ExSemanticSearch.Schemas.ChunkTest do
  use ExSemanticSearch.DataCase

  alias ExSemanticSearch.Schemas.{Chunk, Document}

  @embedding List.duplicate(0.0, ExSemanticSearch.Embed.dimensions())

  defp attrs(overrides) do
    Map.merge(
      %{chunk_text: "Some text", chunk_index: 0, embedding: @embedding, document_id: 1},
      overrides
    )
  end

  describe "changeset/2" do
    test "valid with text, position, page range, heading and embedding" do
      changeset =
        Chunk.changeset(%Chunk{}, attrs(%{heading: "Terms", page_start: 2, page_end: 3}))

      assert changeset.valid?
      assert get_change(changeset, :heading) == "Terms"
    end

    test "requires text, position, embedding and document" do
      changeset = Chunk.changeset(%Chunk{}, %{})

      assert %{
               chunk_text: ["can't be blank"],
               chunk_index: ["can't be blank"],
               embedding: ["can't be blank"],
               document_id: ["can't be blank"]
             } = errors_on(changeset)
    end

    test "reports a missing parent document as a changeset error" do
      assert {:error, changeset} =
               Repo.insert(Chunk.changeset(%Chunk{}, attrs(%{document_id: -1})))

      assert %{document: ["does not exist"]} = errors_on(changeset)
    end

    test "inserts when the parent document exists" do
      document = Repo.insert!(%Document{title: "Parent"})

      assert {:ok, %Chunk{}} =
               Repo.insert(Chunk.changeset(%Chunk{}, attrs(%{document_id: document.id})))
    end
  end
end
