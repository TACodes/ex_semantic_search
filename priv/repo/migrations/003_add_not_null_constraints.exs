defmodule ExSemanticSearch.Repo.Migrations.AddNotNullConstraints do
  use Ecto.Migration

  # Enforce at the database level what the application already guarantees:
  # every document has a title, and every chunk belongs to a document and has
  # text and an embedding.
  #
  # Raw SET/DROP NOT NULL is used instead of `modify/3`, which would also
  # re-declare the column type; Postgres refuses that for chunk_text because
  # the generated searchable_text column depends on it.
  @columns [
    {"documents", "title"},
    {"chunks", "document_id"},
    {"chunks", "chunk_text"},
    {"chunks", "embedding"}
  ]

  def change do
    for {table, column} <- @columns do
      execute(
        "ALTER TABLE #{table} ALTER COLUMN #{column} SET NOT NULL",
        "ALTER TABLE #{table} ALTER COLUMN #{column} DROP NOT NULL"
      )
    end
  end
end
