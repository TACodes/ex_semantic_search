defmodule ExSemanticSearch.Schemas.DocumentTest do
  use ExSemanticSearch.DataCase

  alias ExSemanticSearch.Schemas.Document

  describe "changeset/2" do
    test "valid changeset with title" do
      changeset = Document.changeset(%Document{}, %{title: "Test"})
      assert changeset.valid?
    end

    test "invalid without title" do
      changeset = Document.changeset(%Document{}, %{})
      refute changeset.valid?
      assert %{title: ["can't be blank"]} = errors_on(changeset)
    end

    test "accepts optional source and meta fields" do
      changeset =
        Document.changeset(%Document{}, %{
          title: "Test",
          source: "https://example.com",
          meta: %{"key" => "value"}
        })

      assert changeset.valid?
      assert get_change(changeset, :source) == "https://example.com"
      assert get_change(changeset, :meta) == %{"key" => "value"}
    end

    test "ignores unknown fields" do
      changeset = Document.changeset(%Document{}, %{title: "Test", unknown: "field"})
      assert changeset.valid?
    end
  end
end
