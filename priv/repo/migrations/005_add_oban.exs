defmodule ExSemanticSearch.Repo.Migrations.AddOban do
  use Ecto.Migration

  # Background job tables for document ingestion
  def up, do: Oban.Migration.up(version: 14)
  def down, do: Oban.Migration.down(version: 1)
end
