# Defines custom Postgres types (includes pgvector)
Postgrex.Types.define(
  ExSemanticSearch.PostgrexTypes,
  Pgvector.extensions() ++ Ecto.Adapters.Postgres.extensions(),
  []
)
