defmodule ExSemanticSearch.Schemas.Chunk do
  @moduledoc """
  A searchable piece of a document: its text, section heading, page range,
  position in the document, and pgvector embedding.

  The `searchable_text` tsvector column used for keyword search is generated
  by PostgreSQL from `heading` and `chunk_text` (see migrations), so it isn't
  part of the schema.
  """

  use Ecto.Schema
  import Ecto.Changeset

  @type t :: %__MODULE__{}

  schema "chunks" do
    field :chunk_text, :string
    field :chunk_meta, :map, default: %{}
    field :chunk_index, :integer
    field :heading, :string
    field :page_start, :integer
    field :page_end, :integer
    field :token_count, :integer
    field :embedding, Pgvector.Ecto.Vector

    belongs_to :document, ExSemanticSearch.Schemas.Document

    timestamps()
  end

  def changeset(chunk, attrs) do
    chunk
    |> cast(attrs, [
      :chunk_text,
      :chunk_meta,
      :chunk_index,
      :heading,
      :page_start,
      :page_end,
      :token_count,
      :embedding,
      :document_id
    ])
    |> validate_required([:chunk_text, :chunk_index, :embedding, :document_id])
    |> assoc_constraint(:document)
  end
end
