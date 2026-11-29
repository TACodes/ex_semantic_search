defmodule ExSemanticSearch.CacheTest do
  use ExUnit.Case

  alias ExSemanticSearch.Cache

  setup do
    Cache.invalidate_all()
    :ok
  end

  describe "query embedding cache" do
    test "returns nil for uncached query" do
      assert Cache.get_query_embedding("unknown query") == nil
    end

    test "caches and retrieves query embedding" do
      embedding = List.duplicate(0.1, 384)
      Cache.put_query_embedding("test query", embedding)
      assert Cache.get_query_embedding("test query") == embedding
    end

    test "different queries have independent entries" do
      emb1 = List.duplicate(0.1, 384)
      emb2 = List.duplicate(0.2, 384)
      Cache.put_query_embedding("query1", emb1)
      Cache.put_query_embedding("query2", emb2)
      assert Cache.get_query_embedding("query1") == emb1
      assert Cache.get_query_embedding("query2") == emb2
    end
  end

  describe "search results cache" do
    test "returns nil for uncached results" do
      assert Cache.get_search_results("query", limit: 10) == nil
    end

    test "caches and retrieves search results" do
      results = [%{id: 1, chunk_text: "hello"}]
      Cache.put_search_results("query", [limit: 10], results)
      assert Cache.get_search_results("query", limit: 10) == results
    end

    test "different opts produce different cache keys" do
      results_5 = [%{id: 1}]
      results_10 = [%{id: 1}, %{id: 2}]
      Cache.put_search_results("query", [limit: 5], results_5)
      Cache.put_search_results("query", [limit: 10], results_10)
      assert Cache.get_search_results("query", limit: 5) == results_5
      assert Cache.get_search_results("query", limit: 10) == results_10
    end
  end

  describe "invalidation" do
    test "invalidate_results clears search results but not embeddings" do
      Cache.put_query_embedding("q", List.duplicate(0.0, 384))
      Cache.put_search_results("q", [], [%{id: 1}])

      Cache.invalidate_results()

      assert Cache.get_search_results("q", []) == nil
      assert Cache.get_query_embedding("q") != nil
    end

    test "invalidate_all clears everything" do
      Cache.put_query_embedding("q", List.duplicate(0.0, 384))
      Cache.put_search_results("q", [], [%{id: 1}])

      Cache.invalidate_all()

      assert Cache.get_query_embedding("q") == nil
      assert Cache.get_search_results("q", []) == nil
    end
  end

  describe "TTL expiration" do
    test "expired entries return nil on get" do
      # Directly insert an entry with a past expires_at into ETS
      past = System.monotonic_time(:millisecond) - 1_000
      :ets.insert(:query_embeddings, {"expired_key", [0.1, 0.2], past})

      assert Cache.get_query_embedding("expired_key") == nil
    end

    test "sweep removes expired entries" do
      past = System.monotonic_time(:millisecond) - 1_000
      :ets.insert(:query_embeddings, {"sweep_test_1", [0.1], past})
      :ets.insert(:query_embeddings, {"sweep_test_2", [0.2], past})

      # Fresh entry that should survive
      Cache.put_query_embedding("sweep_test_fresh", [0.3])

      # Trigger sweep
      send(Cache, :sweep)
      # Give the GenServer time to process
      Process.sleep(50)

      assert :ets.lookup(:query_embeddings, "sweep_test_1") == []
      assert :ets.lookup(:query_embeddings, "sweep_test_2") == []
      assert Cache.get_query_embedding("sweep_test_fresh") == [0.3]
    end
  end

  describe "max entries cap" do
    test "drops insert when table is full" do
      # Get current max_entries from config (default 10_000)
      # We'll fill the table and verify the next insert is dropped
      Cache.invalidate_all()

      # Insert max_entries items into query_embeddings
      max =
        Application.get_env(:ex_semantic_search, ExSemanticSearch.Cache)[:max_entries] || 10_000

      for i <- 1..max do
        :ets.insert(
          :query_embeddings,
          {"key_#{i}", [0.0], System.monotonic_time(:millisecond) + 600_000}
        )
      end

      assert :ets.info(:query_embeddings, :size) == max

      # This should be silently dropped
      Cache.put_query_embedding("overflow_key", [1.0])

      # Table size should not have grown
      assert :ets.info(:query_embeddings, :size) == max
      assert Cache.get_query_embedding("overflow_key") == nil
    end
  end
end
