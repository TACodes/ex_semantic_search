import Config

# Configure your database
#
# The MIX_TEST_PARTITION environment variable can be used
# to provide built-in test partitioning in CI environment.
# Run `mix help test` for more information.
config :ex_semantic_search, ExSemanticSearch.Repo,
  username: "ex_semantic_search",
  password: "ex_semantic_search_dev",
  hostname: "localhost",
  database: "ex_semantic_search_test#{System.get_env("MIX_TEST_PARTITION")}",
  pool: Ecto.Adapters.SQL.Sandbox,
  pool_size: 10

# We don't run a server during test. If one is required,
# you can enable the server option below.
config :ex_semantic_search, ExSemanticSearchWeb.Endpoint,
  http: [ip: {127, 0, 0, 1}, port: 4002],
  secret_key_base: "OaL0rI3JPF3PE67qyI5dNXxggZArEK9izm+yDvD2s40EJpo8JJXpB1Gs6iSig4E5",
  server: false

# Suppress log output during tests. Sandbox teardown can race with
# background tasks (search/ingest) producing noisy but harmless
# Postgrex disconnection errors. Test failures are caught by assertions.
config :logger, level: :none

# Initialize plugs at runtime for faster test compilation
config :phoenix, :plug_init_mode, :runtime

# Enable helpful, but potentially expensive runtime checks
config :phoenix_live_view,
  enable_expensive_runtime_checks: true

# Sort query params output of verified routes for robust url comparisons
config :phoenix,
  sort_verified_routes_query_params: true

# Jobs are run explicitly in tests (Oban.Testing)
config :ex_semantic_search, Oban, testing: :manual

# Don't touch jobs or documents at startup
config :ex_semantic_search, :recovery, false

# Original files of test documents
config :ex_semantic_search, ExSemanticSearch.Storage,
  root: Path.expand("../tmp/test_storage", __DIR__)
