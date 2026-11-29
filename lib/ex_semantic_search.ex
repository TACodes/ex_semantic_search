defmodule ExSemanticSearch do
  @moduledoc """
  Semantic search engine combining vector similarity and full-text keyword
  search with Reciprocal Rank Fusion.

  Documents are chunked, embedded via a local transformer model
  (BAAI/bge-small-en-v1.5), and stored in PostgreSQL with pgvector.
  Search queries run hybrid retrieval — cosine-distance nearest-neighbour
  plus ts_rank full-text search — merged and deduplicated through RRF.
  """
end
