defmodule ExSemanticSearch.Repo.Migrations.InitialSchema do
  use Ecto.Migration

  def up do
    execute("CREATE EXTENSION IF NOT EXISTS vector")

    create table(:documents) do
      add :title, :string
      add :source, :string
      add :meta, :map
      timestamps()
    end

    create table(:chunks) do
      add :document_id, references(:documents, on_delete: :delete_all)
      add :chunk_text, :text
      add :chunk_meta, :map
      # Dimension must match your embedding model: BAAI/bge-small-en-v1.5 => 384
      add :embedding, :vector, size: 384
      timestamps()
    end

    create index(:chunks, [:document_id])

    execute("""
    CREATE INDEX chunks_embedding_index
      ON chunks USING hnsw (embedding vector_cosine_ops)
    """)

    execute("""
    ALTER TABLE chunks
    ADD COLUMN searchable_text tsvector
    GENERATED ALWAYS AS (to_tsvector('english', coalesce(chunk_text, ''))) STORED
    """)

    execute("""
    CREATE INDEX chunks_searchable_text_idx
      ON chunks USING gin(searchable_text)
    """)

    execute("""
    CREATE INDEX chunks_document_id_chunk_index_idx
      ON chunks (document_id, ((chunk_meta->>'chunk_index')::int))
    """)
  end

  def down do
    execute("DROP INDEX IF EXISTS chunks_document_id_chunk_index_idx")
    execute("DROP INDEX IF EXISTS chunks_searchable_text_idx")
    execute("DROP INDEX IF EXISTS chunks_embedding_index")
    drop index(:chunks, [:document_id])
    drop table(:chunks)
    drop table(:documents)
    execute("DROP EXTENSION IF EXISTS vector")
  end
end
