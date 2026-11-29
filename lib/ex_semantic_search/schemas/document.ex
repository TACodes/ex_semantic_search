defmodule ExSemanticSearch.Schemas.Document do
  @moduledoc """
  Schema for ingested documents. Each document has a title and optional
  source/meta fields, with a one-to-many relationship to `Chunk`.
  """

  use Ecto.Schema
  import Ecto.Changeset

  @type t :: %__MODULE__{}

  schema "documents" do
    field :title, :string
    field :source, :string
    field :meta, :map

    has_many :chunks, ExSemanticSearch.Schemas.Chunk

    timestamps()
  end

  def changeset(document, attrs) do
    document
    |> cast(attrs, [:title, :source, :meta])
    |> validate_required([:title])
  end
end
