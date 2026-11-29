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

# Chunker defaults
config :ex_semantic_search, ExSemanticSearch.Chunker,
  chunk_size: 1000,
  overlap: 200

# Cache settings
config :ex_semantic_search, ExSemanticSearch.Cache,
  embedding_ttl_ms: :timer.minutes(30),
  search_results_ttl_ms: :timer.minutes(25),
  sweep_interval_ms: :timer.minutes(2),
  max_entries: 10_000

# Embedding model, pinned to a Hugging Face commit so embeddings are reproducible.
# Changing the model requires `mix reembed` (and a migration if dimensions change).
config :ex_semantic_search, ExSemanticSearch.Embed,
  model_repo:
    {:hf, "BAAI/bge-small-en-v1.5", revision: "5c38ec7c405ec4b44b94cc5a9bb96e735b38267a"},
  query_prefix: "Represent this sentence for searching relevant passages: ",
  embed_concurrency: 32,
  # Nx.Serving batching; the batch size is also the EXLA compile batch size
  query_batch_size: 1,
  query_batch_timeout: 0,
  document_batch_size: 32,
  document_batch_timeout: 50

# Search settings (Reciprocal Rank Fusion smoothing constant)
config :ex_semantic_search, ExSemanticSearch.Search, rrf_k: 60

# File parser settings
config :ex_semantic_search, ExSemanticSearch.FileParser, max_text_length: 5_000_000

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
