# This file is responsible for configuring your application
# and its dependencies with the aid of the Config module.
#
# This configuration file is loaded before any dependency and
# is restricted to this project.

# General application configuration
import Config

config :ex_semantic_search,
  ecto_repos: [ExSemanticSearch.Repo],
  generators: [timestamp_type: :utc_datetime, binary_id: true]

# Chunk sizes, in embedding-model tokens. max_tokens is the hard limit for the
# embedded text (title + heading + chunk); the model reads 512 tokens
# including its 2 special tokens.
config :ex_semantic_search, ExSemanticSearch.Chunker,
  target_tokens: 300,
  overlap_tokens: 45,
  max_tokens: 510

# Cache settings
config :ex_semantic_search, ExSemanticSearch.Cache,
  embedding_ttl_ms: :timer.minutes(30),
  search_results_ttl_ms: :timer.minutes(25),
  sweep_interval_ms: :timer.minutes(2),
  max_entries: 10_000

# Embedding model, pinned to a Hugging Face commit so embeddings are reproducible.
# Changing the model requires `mix search.reindex`; a different dimension also
# needs a migration (see README).
config :ex_semantic_search, ExSemanticSearch.Embed,
  model_repo:
    {:hf, "BAAI/bge-small-en-v1.5", revision: "5c38ec7c405ec4b44b94cc5a9bb96e735b38267a"},
  dimensions: 384,
  # The model card recommends the [CLS] token, but mean pooling scored better
  # in `mix search.eval` (vector search alone and the full pipeline)
  pooling: :mean_pooling,
  max_tokens: 512,
  query_prefix: "Represent this sentence for searching relevant passages: ",
  # Inputs are padded to the smallest of these lengths that fits. Finer steps
  # mean less padding: documents embed ~15% faster than with 128-token steps
  query_sequence_lengths: [64, 256],
  document_sequence_lengths: [128, 192, 256, 320, 384, 448, 512],
  # Nx.Serving batching; the batch size is also the EXLA compile batch size.
  # 16 is as fast as 32 on long documents (64 is slower) and wastes less on
  # short ones, whose last batch is padded to the full size
  query_batch_size: 1,
  query_batch_timeout: 0,
  document_batch_size: 16,
  document_batch_timeout: 50

# Cross-encoder that re-scores the top search candidates (read at runtime).
# bge-reranker-base gave the best results on every document type in
# `mix search.eval` (~4-5 s per search on a 16-core CPU). For ~1 s searches
# with somewhat lower quality, use cross-encoder/ms-marco-MiniLM-L6-v2
# (revision 233902d25c440f23af6f7d6e94d2946bac0bee0a).
config :ex_semantic_search, ExSemanticSearch.Rerank,
  enabled: true,
  model_repo:
    {:hf, "BAAI/bge-reranker-base", revision: "2cfc18c9415c912f9d8155881c133215df768a70"},
  batch_size: 4

# Search pipeline. Thresholds are reranker probabilities for the
# Strong / Possible / Weak labels, calibrated with `mix search.eval`.
config :ex_semantic_search, ExSemanticSearch.Search,
  rrf_k: 60,
  semantic_weight: 1.0,
  keyword_weight: 1.0,
  candidates: 60,
  rerank_candidates: 20,
  ef_search: 200,
  strong_threshold: 0.5,
  possible_threshold: 0.1

# File parser settings
config :ex_semantic_search, ExSemanticSearch.FileParser, max_text_length: 5_000_000

# Background ingestion. One job at a time: embedding already uses every core.
config :ex_semantic_search, Oban,
  repo: ExSemanticSearch.Repo,
  queues: [ingest: 1],
  plugins: [
    {Oban.Plugins.Pruner, max_age: 7 * 24 * 60 * 60},
    {Oban.Plugins.Lifeline, rescue_after: :timer.minutes(60)}
  ]

config :ex_semantic_search, ExSemanticSearch.Repo, types: ExSemanticSearch.PostgrexTypes

# Run Nx tensor operations on EXLA (CPU/GPU) instead of the pure-Elixir backend
config :nx, default_backend: EXLA.Backend

# Configure the endpoint
config :ex_semantic_search, ExSemanticSearchWeb.Endpoint,
  url: [host: "localhost"],
  adapter: Bandit.PhoenixAdapter,
  render_errors: [
    formats: [html: ExSemanticSearchWeb.ErrorHTML, json: ExSemanticSearchWeb.ErrorJSON],
    layout: false
  ],
  pubsub_server: ExSemanticSearch.PubSub,
  live_view: [signing_salt: "5Wjo+a1f"]

# Configure esbuild (the version is required)
config :esbuild,
  version: "0.28.2",
  ex_semantic_search: [
    args:
      ~w(js/app.js --bundle --target=es2022 --outdir=../priv/static/assets/js --external:/fonts/* --external:/images/* --alias:@=.),
    cd: Path.expand("../assets", __DIR__),
    env: %{"NODE_PATH" => [Path.expand("../deps", __DIR__), Mix.Project.build_path()]}
  ]

# Configure tailwind (the version is required)
config :tailwind,
  version: "4.3.3",
  ex_semantic_search: [
    args: ~w(
      --input=assets/css/app.css
      --output=priv/static/assets/css/app.css
    ),
    cd: Path.expand("..", __DIR__)
  ]

# Configure Elixir's Logger
config :logger, :default_formatter,
  format: "$time $metadata[$level] $message\n",
  metadata: [:request_id]

# Use Jason for JSON parsing in Phoenix
config :phoenix, :json_library, Jason

# Import environment specific config. This must remain at the bottom
# of this file so it overrides the configuration defined above.
import_config "#{config_env()}.exs"
