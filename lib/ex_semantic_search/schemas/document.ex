defmodule ExSemanticSearch.Schemas.Document do
  @moduledoc """
  An ingested document: its title, the stored original file, and indexing
  status. Chunks (`ExSemanticSearch.Schemas.Chunk`) hold the searchable text.

  ## Status

    * `"queued"` - waiting for the ingestion worker
    * `"processing"` - being parsed, chunked and embedded
    * `"ready"` - searchable
    * `"failed"` - ingestion failed; `error` says why
    * `"needs_reindex"` - indexed with an older model or chunker; still
      searchable, re-indexed automatically

  """

  use Ecto.Schema
  import Ecto.Changeset

  @type t :: %__MODULE__{}

  @statuses ~w(queued processing ready failed needs_reindex)
  @max_title_length 255
  @max_tags 20
  @max_tag_length 40

  schema "documents" do
    field :title, :string
    # "upload", "paste" or "import"
    field :source, :string
    field :meta, :map, default: %{}
    field :filename, :string
    field :content_type, :string
    field :byte_size, :integer
    field :sha256, :string
    field :storage_key, :string
    field :page_count, :integer
    field :status, :string, default: "queued"
    field :error, :string
    field :chunk_count, :integer, default: 0
    field :tags, {:array, :string}, default: []
    field :indexed_at, :utc_datetime

    has_many :chunks, ExSemanticSearch.Schemas.Chunk

    timestamps()
  end

  @doc "Statuses a document can have."
  def statuses, do: @statuses

  @doc "Changeset for creating a document."
  def changeset(document, attrs) do
    document
    |> cast(attrs, [
      :title,
      :source,
      :meta,
      :filename,
      :content_type,
      :byte_size,
      :sha256,
      :storage_key,
      :status,
      :tags
    ])
    |> validate_required([:title])
    |> validate_title()
    |> validate_inclusion(:status, @statuses)
    |> normalize_tags()
    |> unique_constraint(:sha256, name: :documents_sha256_index)
  end

  @doc "Changeset for editing a document's title and tags."
  def edit_changeset(document, attrs) do
    document
    |> cast(attrs, [:title, :tags])
    |> validate_required([:title])
    |> validate_title()
    |> normalize_tags()
  end

  defp validate_title(changeset) do
    changeset
    |> update_change(:title, &String.trim/1)
    |> validate_length(:title, min: 1, max: @max_title_length)
  end

  # Tags are trimmed, lowercased and de-duplicated; empty ones are dropped
  defp normalize_tags(changeset) do
    changeset
    |> update_change(:tags, fn tags ->
      tags
      |> Enum.map(&(&1 |> String.trim() |> String.downcase()))
      |> Enum.reject(&(&1 == ""))
      |> Enum.uniq()
    end)
    |> validate_length(:tags, max: @max_tags)
    |> validate_change(:tags, fn :tags, tags ->
      if Enum.any?(tags, &(String.length(&1) > @max_tag_length)),
        do: [tags: "each tag can be at most #{@max_tag_length} characters"],
        else: []
    end)
  end

  @doc "Splits user input like \"contracts, client x\" into tags."
  @spec parse_tags(String.t() | nil) :: [String.t()]
  def parse_tags(nil), do: []

  def parse_tags(input) do
    input
    |> String.split(",")
    |> Enum.map(&(&1 |> String.trim() |> String.downcase()))
    |> Enum.reject(&(&1 == ""))
    |> Enum.uniq()
  end
end
