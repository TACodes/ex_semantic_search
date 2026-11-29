defmodule ExSemanticSearch.Repo.Migrations.AddDocumentsInsertedAtIndex do
  use Ecto.Migration

  def change do
    create index(:documents, ["inserted_at DESC", "id DESC"],
             name: :documents_inserted_at_desc_idx
           )
  end
end
