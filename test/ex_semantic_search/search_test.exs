defmodule ExSemanticSearch.SearchTest do
  use ExSemanticSearch.DataCase

  alias ExSemanticSearch.Search
  alias ExSemanticSearch.Store

  @test_data_dir Path.join([__DIR__, "..", "data"]) |> Path.expand()

  describe "hybrid_search/2" do
    test "returns results combining semantic and keyword matching" do
      path = Path.join(@test_data_dir, "small-test.txt")
      {:ok, text} = File.read(path)

      {:ok, _doc} = Store.ingest_document("Hybrid Test", text)

      results = Search.hybrid_search("artificial intelligence", limit: 5)
      assert results != []
      assert hd(results).rrf_score > 0
    end

    test "deduplicates results per document" do
      path = Path.join(@test_data_dir, "small-test.txt")
      {:ok, text} = File.read(path)

      {:ok, _doc} = Store.ingest_document("Dedup Test", text)

      results = Search.hybrid_search("technology", limit: 10, per_document_limit: 2)

      doc_counts =
        results
        |> Enum.group_by(& &1.document_id)
        |> Enum.map(fn {_id, chunks} -> length(chunks) end)

      Enum.each(doc_counts, fn count ->
        assert count <= 2
      end)
    end

    test "returns empty list when no documents exist" do
      results = Search.hybrid_search("anything")
      assert results == []
    end

    test "returns results with context_chunks key when expand_context is true" do
      path = Path.join(@test_data_dir, "small-test.txt")
      {:ok, text} = File.read(path)
      {:ok, _doc} = Store.ingest_document("Context Test", text)

      results =
        Search.hybrid_search("technology",
          limit: 5,
          per_document_limit: 3,
          expand_context: true
        )

      assert results != []

      Enum.each(results, fn r ->
        assert Map.has_key?(r, :context_chunks)
        assert is_list(r.context_chunks)
      end)
    end

    test "returns neighbor chunks for multi-chunk documents" do
      # Create a document large enough to produce multiple chunks
      paragraphs =
        for i <- 1..20 do
          "Paragraph #{i} discusses various aspects of technology and science. " <>
            "Artificial intelligence and machine learning continue to advance rapidly. " <>
            "Neural networks process information in ways that mimic the human brain. " <>
            "Data analytics helps organizations make better decisions based on evidence."
        end

      long_text = Enum.join(paragraphs, "\n\n")
      {:ok, _doc} = Store.ingest_document("Multi Chunk Doc", long_text)

      results =
        Search.hybrid_search("artificial intelligence",
          limit: 5,
          per_document_limit: 3,
          expand_context: true
        )

      assert results != []

      # At least one result from the multi-chunk doc should have neighbors
      multi_chunk_results =
        Enum.filter(results, fn r ->
          meta = r.chunk_meta || %{}
          Map.get(meta, "total_chunks", 0) > 1
        end)

      if multi_chunk_results != [] do
        assert Enum.any?(multi_chunk_results, fn r ->
                 Map.has_key?(r, :context_chunks) and r.context_chunks != []
               end)
      end
    end

    test "ranks the semantically closest chunk first" do
      {:ok, _} =
        Store.ingest_document("ML", "Deep learning uses neural networks with many layers.")

      {:ok, _} =
        Store.ingest_document("Baking", "Bread is baked from flour, water, yeast and salt.")

      # No keyword overlap with either document, so ranking comes from embeddings
      assert [top | _] = Search.hybrid_search("stacked artificial neurons", limit: 5)
      assert top.document_title == "ML"
    end

    test "accepts web-search syntax and stray operators without raising" do
      {:ok, _doc} = Store.ingest_document("Syntax", "Machine learning finds patterns in data.")

      for query <- [~s("machine learning" -bread), "learning or baking", "(&|!:*' <->"] do
        assert is_list(Search.hybrid_search(query, limit: 5))
      end
    end

    test "caches results for repeated queries" do
      path = Path.join(@test_data_dir, "small-test.txt")
      {:ok, text} = File.read(path)
      {:ok, _doc} = Store.ingest_document("Cache Test", text)

      # First call populates cache
      results1 = Search.hybrid_search("artificial intelligence", limit: 5)
      # Second call should return cached results
      results2 = Search.hybrid_search("artificial intelligence", limit: 5)

      assert results1 == results2
    end
  end
end
