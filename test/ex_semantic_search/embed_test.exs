defmodule ExSemanticSearch.EmbedTest do
  use ExUnit.Case

  alias ExSemanticSearch.Embed

  setup do
    ExSemanticSearch.Cache.invalidate_all()
    :ok
  end

  describe "embed_document!/1" do
    test "returns a unit-length 384-dimensional embedding" do
      result = Embed.embed_document!("Hello world")
      assert length(result) == 384
      assert Enum.all?(result, &is_float/1)

      # The serving L2-normalizes, so cosine similarity is a plain dot product
      norm = result |> Enum.map(&(&1 * &1)) |> Enum.sum() |> :math.sqrt()
      assert_in_delta norm, 1.0, 1.0e-4
    end
  end

  describe "embed_documents!/1" do
    test "returns embeddings for multiple texts" do
      texts = ["First sentence", "Second sentence", "Third sentence"]
      results = Embed.embed_documents!(texts)

      assert length(results) == 3

      Enum.each(results, fn emb ->
        assert is_list(emb)
        assert length(emb) == 384
      end)
    end

    test "preserves input order and reports progress" do
      texts = ["First doc", "Second doc"]
      test_pid = self()
      progress_fn = &send(test_pid, {:progress, &1})

      assert Embed.embed_documents!(texts, progress_fn: progress_fn) ==
               Enum.map(texts, &Embed.embed_document!/1)

      assert_received {:progress, {1, 2}}
      assert_received {:progress, {2, 2}}
    end

    test "returns empty list for empty input" do
      assert Embed.embed_documents!([]) == []
    end
  end

  describe "embed_query!/1" do
    test "returns a 384-dimensional embedding with query prefix applied" do
      result = Embed.embed_query!("What is machine learning?")
      assert is_list(result)
      assert length(result) == 384
      assert Enum.all?(result, &is_float/1)
    end

    test "query embedding differs from document embedding for same text" do
      text = "machine learning basics"
      query_emb = Embed.embed_query!(text)
      doc_emb = Embed.embed_document!(text)
      assert query_emb != doc_emb
    end

    test "returns cached embedding on second call" do
      text = "cache test query"
      first = Embed.embed_query!(text)
      second = Embed.embed_query!(text)
      assert first == second
    end
  end
end
