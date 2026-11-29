defmodule ExSemanticSearch.Schemas.DocumentTest do
  use ExSemanticSearch.DataCase

  alias ExSemanticSearch.Schemas.Document

  describe "changeset/2" do
    test "valid with a title, queued by default" do
      changeset = Document.changeset(%Document{}, %{title: "Test"})
      assert changeset.valid?
      assert Ecto.Changeset.get_field(changeset, :status) == "queued"
    end

    test "requires a non-blank title of at most 255 characters" do
      assert %{title: ["can't be blank"]} = errors_on(Document.changeset(%Document{}, %{}))

      assert %{title: [_]} =
               errors_on(Document.changeset(%Document{}, %{title: String.duplicate("a", 256)}))
    end

    test "rejects unknown statuses" do
      assert %{status: ["is invalid"]} =
               errors_on(Document.changeset(%Document{}, %{title: "T", status: "weird"}))
    end

    test "normalizes tags" do
      changeset =
        Document.changeset(%Document{}, %{title: "T", tags: [" Finance", "finance", "", "Q1 "]})

      assert Ecto.Changeset.get_change(changeset, :tags) == ["finance", "q1"]
    end

    test "limits tag length" do
      changeset =
        Document.changeset(%Document{}, %{title: "T", tags: [String.duplicate("x", 41)]})

      assert %{tags: [_]} = errors_on(changeset)
    end

    test "enforces one document per file content" do
      Repo.insert!(Document.changeset(%Document{}, %{title: "A", sha256: "abc"}))

      assert {:error, changeset} =
               Repo.insert(Document.changeset(%Document{}, %{title: "B", sha256: "abc"}))

      assert %{sha256: ["has already been taken"]} = errors_on(changeset)
    end
  end

  test "parse_tags/1 splits comma-separated input" do
    assert Document.parse_tags(" Contracts, client X,,contracts ") == ["contracts", "client x"]
    assert Document.parse_tags(nil) == []
  end
end
