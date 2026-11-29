defmodule ExSemanticSearch.Repo.Migrations.ProfessionalDocuments do
  use Ecto.Migration

  # Stored originals, indexing status, tags and page-aware chunks.
  #
  # Existing documents keep working: they are marked "needs_reindex" and
  # re-embedded in the background (their chunk text is kept). If the
  # embedding model's dimension changed, their old vectors can't be used and
  # are dropped until that re-embedding finishes.
  def up do
    alter table(:documents) do
      add :filename, :string
      add :content_type, :string
      add :byte_size, :bigint
      add :sha256, :string
      add :storage_key, :string
      add :page_count, :integer
      add :status, :string, null: false, default: "queued"
      add :error, :text
      add :chunk_count, :integer, null: false, default: 0
      add :tags, {:array, :string}, null: false, default: []
      add :indexed_at, :utc_datetime
    end

    execute "UPDATE documents SET meta = '{}' WHERE meta IS NULL"

    execute "ALTER TABLE documents ALTER COLUMN meta SET DEFAULT '{}', ALTER COLUMN meta SET NOT NULL"

    create unique_index(:documents, [:sha256])
    create index(:documents, [:tags], using: :gin)
    create index(:documents, [:status])

    alter table(:chunks) do
      add :chunk_index, :integer
      add :heading, :text
      add :page_start, :integer
      add :page_end, :integer
      add :token_count, :integer
    end

    execute "UPDATE chunks SET chunk_index = COALESCE((chunk_meta->>'chunk_index')::int, 0)"
    execute "ALTER TABLE chunks ALTER COLUMN chunk_index SET NOT NULL"
    execute "UPDATE chunks SET chunk_meta = '{}' WHERE chunk_meta IS NULL"

    execute "DROP INDEX IF EXISTS chunks_document_id_chunk_index_idx"
    create index(:chunks, [:document_id, :chunk_index])

    # Keyword search now also matches the section heading
    execute "DROP INDEX IF EXISTS chunks_searchable_text_idx"
    execute "ALTER TABLE chunks DROP COLUMN searchable_text"

    execute """
    ALTER TABLE chunks ADD COLUMN searchable_text tsvector
    GENERATED ALWAYS AS (
      to_tsvector('english', coalesce(heading, '') || ' ' || chunk_text)
    ) STORED
    """

    execute "CREATE INDEX chunks_searchable_text_idx ON chunks USING gin(searchable_text)"

    # Embeddings may be missing while a legacy document is re-embedded
    resize_embeddings(ExSemanticSearch.Embed.dimensions())

    execute """
    UPDATE documents d
    SET status = 'needs_reindex',
        chunk_count = (SELECT count(*) FROM chunks c WHERE c.document_id = d.id)
    """
  end

  def down do
    raise Ecto.MigrationError,
          "ProfessionalDocuments cannot be rolled back: chunks were re-indexed. Restore a backup instead."
  end

  defp resize_embeddings(dimensions) do
    %{rows: [[current]]} =
      repo().query!("""
      SELECT atttypmod FROM pg_attribute
      WHERE attrelid = 'chunks'::regclass AND attname = 'embedding'
      """)

    execute "DROP INDEX IF EXISTS chunks_embedding_index"

    if current == dimensions do
      execute "ALTER TABLE chunks ALTER COLUMN embedding DROP NOT NULL"
    else
      execute "ALTER TABLE chunks DROP COLUMN embedding"
      execute "ALTER TABLE chunks ADD COLUMN embedding vector(#{dimensions})"
    end

    execute """
    CREATE INDEX chunks_embedding_index ON chunks USING hnsw (embedding vector_cosine_ops)
    """
  end
end
