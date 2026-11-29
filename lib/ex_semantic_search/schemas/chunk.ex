defmodule ExSemanticSearch.Schemas.Chunk do
  @moduledoc """
  Schema for document chunks. Stores chunk text, metadata (e.g. chunk_index),
  and a pgvector embedding for cosine-similarity search.
  """

  use Ecto.Schema
  import Ecto.Changeset

  @type t :: %__MODULE__{}

  schema "chunks" do
    field :chunk_text, :string
    field :chunk_meta, :map

    # pgvector Ecto type for vector columns:
    # note: Pgvector.Ecto.Vector is provided by the pgvector-elixir package.
    field :embedding, Pgvector.Ecto.Vector

    belongs_to :document, ExSemanticSearch.Schemas.Document

    timestamps()
  end

  def changeset(chunk, attrs) do
    chunk
    |> cast(attrs, [:chunk_text, :chunk_meta, :embedding, :document_id])
    |> validate_required([:chunk_text, :embedding, :document_id])
    |> assoc_constraint(:document)
  end
end
