defmodule ExSemanticSearch.Cache do
  @moduledoc """
  ETS-based cache for query embeddings and search results.

  Both caches use TTL-based expiration with lazy cleanup on read
  and periodic sweeps. Search results are also invalidated explicitly
  on document changes.
  """

  use GenServer
  require Logger

  @embedding_ttl_ms Application.compile_env(
                      :ex_semantic_search,
                      [__MODULE__, :embedding_ttl_ms],
                      :timer.minutes(30)
                    )
  @search_results_ttl_ms Application.compile_env(
                           :ex_semantic_search,
                           [__MODULE__, :search_results_ttl_ms],
                           :timer.minutes(25)
                         )
  @sweep_interval_ms Application.compile_env(
                       :ex_semantic_search,
                       [__MODULE__, :sweep_interval_ms],
                       :timer.minutes(2)
                     )
  @max_entries Application.compile_env(:ex_semantic_search, [__MODULE__, :max_entries], 10_000)

  # --- Public API ---

  @doc "Starts the cache GenServer and creates ETS tables for query embeddings and search results."
  @spec start_link(keyword()) :: GenServer.on_start()
  def start_link(opts \\ []) do
    GenServer.start_link(__MODULE__, opts, name: __MODULE__)
  end

  @spec get_query_embedding(String.t()) :: [float()] | nil
  def get_query_embedding(query) when is_binary(query) do
    get(:query_embeddings, query)
  end

  @spec put_query_embedding(String.t(), [float()]) :: :ok
  def put_query_embedding(query, embedding) when is_binary(query) do
    put(:query_embeddings, query, embedding, @embedding_ttl_ms)
  end

  @spec get_search_results(String.t(), keyword()) :: list() | nil
  def get_search_results(query, opts) do
    key = {query, opts_hash(opts)}
    get(:search_results, key)
  end

  @spec put_search_results(String.t(), keyword(), list()) :: :ok
  def put_search_results(query, opts, results) do
    key = {query, opts_hash(opts)}
    put(:search_results, key, results, @search_results_ttl_ms)
  end

  @spec invalidate_results() :: :ok
  def invalidate_results do
    :ets.delete_all_objects(:search_results)
    :ok
  end

  @spec invalidate_all() :: :ok
  def invalidate_all do
    :ets.delete_all_objects(:query_embeddings)
    :ets.delete_all_objects(:search_results)
    :ok
  end

  # --- GenServer Callbacks ---

  @impl true
  def init(_opts) do
    :ets.new(:query_embeddings, [:named_table, :public, :set, read_concurrency: true])
    :ets.new(:search_results, [:named_table, :public, :set, read_concurrency: true])
    schedule_sweep()
    {:ok, %{}}
  end

  @impl true
  def handle_info(:sweep, state) do
    now = System.monotonic_time(:millisecond)
    sweep_table(:query_embeddings, now)
    sweep_table(:search_results, now)
    schedule_sweep()
    {:noreply, state}
  end

  # --- Private Helpers ---

  defp get(table, key) do
    case :ets.lookup(table, key) do
      [{^key, value, expires_at}] ->
        if System.monotonic_time(:millisecond) < expires_at do
          value
        else
          :ets.delete(table, key)
          nil
        end

      [] ->
        nil
    end
  end

  defp put(table, key, value, ttl_ms) do
    if :ets.info(table, :size) < @max_entries do
      expires_at = System.monotonic_time(:millisecond) + ttl_ms
      :ets.insert(table, {key, value, expires_at})
    else
      Logger.warning("Cache table #{table} is full (#{@max_entries} entries), dropping insert")
    end

    :ok
  end

  defp opts_hash(opts) do
    :erlang.phash2(Enum.sort(opts))
  end

  defp sweep_table(table, now) do
    count =
      :ets.select_delete(table, [
        {{:_, :_, :"$1"}, [{:<, :"$1", now}], [true]}
      ])

    if count > 0 do
      Logger.debug("Cache sweep: removed #{count} expired entries from #{table}")
    end
  end

  defp schedule_sweep do
    Process.send_after(self(), :sweep, @sweep_interval_ms)
  end
end
