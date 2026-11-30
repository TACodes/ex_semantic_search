defmodule ExSemanticSearch.EmbedTest do
  use ExUnit.Case

  alias ExSemanticSearch.{Chunker, Embed, FileParser}

  @dims Embed.dimensions()

  setup do
    ExSemanticSearch.Cache.invalidate_all()
    :ok
  end

  describe "embed_document!/1" do
    test "returns a unit-length embedding of the configured size" do
      result = Embed.embed_document!("Hello world")
      assert length(result) == @dims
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
        assert length(emb) == @dims
      end)
    end

    test "preserves input order and reports progress" do
      texts = ["First doc", "Second doc"]
      test_pid = self()
      progress_fn = &send(test_pid, {:progress, &1})

      assert Embed.embed_documents!(texts, progress_fn: progress_fn) ==
               Enum.map(texts, &Embed.embed_document!/1)

      # Reported per batch; both fit in one
      assert_received {:progress, {2, 2}}
    end

    test "returns empty list for empty input" do
      assert Embed.embed_documents!([]) == []
    end
  end

  describe "embed_query!/1" do
    test "returns an embedding with the query prefix applied" do
      result = Embed.embed_query!("What is machine learning?")
      assert is_list(result)
      assert length(result) == @dims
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

  describe "count_tokens/1" do
    test "counts model tokens without special tokens or truncation" do
      long = String.duplicate("word ", 2_000)
      assert [count_short, count_long] = Embed.count_tokens(["hello world", long])

      assert count_short == 2
      assert count_long == 2_000
      assert Embed.count_tokens([]) == []
    end
  end

  describe "chunk size" do
    # The whole point of measuring in tokens: no chunk may be longer than the
    # model reads, or its end would silently be left out of the embedding
    @tag :test_documents
    test "no chunk of real documents exceeds the model's input limit" do
      for {file, ext} <- [{"goog-10-k.md", ".md"}, {"eval/nist-sp-800-63b.pdf", ".pdf"}] do
        {:ok, parsed} = FileParser.parse(Path.join([__DIR__, "..", "data", file]), ext)

        chunks =
          Chunker.chunk_blocks(parsed.blocks,
            title: "A fairly long document title for this test",
            token_counter: &Embed.count_tokens/1,
            max_tokens: Embed.chunk_token_limit()
          )

        counts = chunks |> Enum.map(& &1.embed_text) |> Embed.count_tokens()
        assert Enum.max(counts) + 2 <= Embed.max_tokens(), "#{file}: #{Enum.max(counts)} tokens"
      end
    end
  end
end
