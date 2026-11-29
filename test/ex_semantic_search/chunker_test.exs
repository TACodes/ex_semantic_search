defmodule ExSemanticSearch.ChunkerTest do
  use ExUnit.Case, async: true

  alias ExSemanticSearch.Chunker

  describe "chunk/2" do
    test "returns a single chunk for short text" do
      text = "This is a short piece of text."
      assert [chunk] = Chunker.chunk(text)
      assert chunk == text
    end

    test "splits text by paragraphs" do
      text = "First paragraph.\n\nSecond paragraph.\n\nThird paragraph."
      chunks = Chunker.chunk(text, chunk_size: 500, overlap: 0)
      assert length(chunks) == 1
      assert hd(chunks) =~ "First paragraph."
    end

    test "splits long paragraphs into smaller chunks" do
      long_text = String.duplicate("This is a sentence. ", 50)
      chunks = Chunker.chunk(long_text, chunk_size: 100, overlap: 0)
      assert length(chunks) > 1

      Enum.each(chunks, fn chunk ->
        assert String.length(chunk) <= 100
      end)
    end

    test "applies overlap between chunks" do
      text = "First paragraph is here.\n\nSecond paragraph follows.\n\nThird paragraph ends."
      chunks = Chunker.chunk(text, chunk_size: 30, overlap: 10)

      if length(chunks) > 1 do
        second = Enum.at(chunks, 1)
        assert String.length(second) > 0
      end
    end

    test "handles empty text" do
      assert Chunker.chunk("") == []
    end

    test "handles text with only whitespace" do
      assert Chunker.chunk("   \n\n   ") == []
    end

    test "respects custom chunk_size" do
      text = String.duplicate("Word. ", 200)
      chunks = Chunker.chunk(text, chunk_size: 50, overlap: 0)
      assert length(chunks) > 1
    end

    test "splits at word boundaries, never mid-word" do
      text = String.duplicate("longword ", 100)
      chunks = Chunker.chunk(text, chunk_size: 50, overlap: 0)

      Enum.each(chunks, fn chunk ->
        trimmed = String.trim(chunk)
        refute String.starts_with?(trimmed, " ")
        refute String.ends_with?(trimmed, " ")

        words = String.split(trimmed, ~r/\s+/, trim: true)

        Enum.each(words, fn word ->
          assert word == "longword"
        end)
      end)
    end

    test "overlap uses complete sentences when available" do
      text =
        "First sentence here. Second sentence here.\n\n" <>
          "Third sentence here. Fourth sentence here."

      chunks = Chunker.chunk(text, chunk_size: 50, overlap: 30)

      if length(chunks) > 1 do
        second = Enum.at(chunks, 1)
        # The overlap should start at a sentence or word boundary, not mid-word
        first_char = String.first(second)
        assert first_char =~ ~r/[A-Z\w]/
      end
    end

    test "splits before sentences that open with a typographic quote" do
      text = "Alpha beta gamma. “Delta epsilon zeta.”"

      assert Chunker.chunk(text, chunk_size: 25, overlap: 0) ==
               ["Alpha beta gamma.", "“Delta epsilon zeta.”"]
    end

    test "does not split after abbreviations" do
      text = "Dr. Smith met Mr. Jones. They talked about the U.S. economy today."

      assert Chunker.chunk(text, chunk_size: 45, overlap: 0) ==
               ["Dr. Smith met Mr. Jones.", "They talked about the U.S. economy today."]
    end

    test "recognizes markdown headings as section boundaries" do
      text = "## Introduction\nThis is the intro.\n\n## Methods\nThis describes methods."
      chunks = Chunker.chunk(text, chunk_size: 500, overlap: 0)

      has_heading =
        Enum.any?(chunks, fn chunk ->
          String.contains?(chunk, "## Introduction") or String.contains?(chunk, "## Methods")
        end)

      assert has_heading
    end
  end

  describe "chunk_with_metadata/2" do
    test "returns correct chunk indices and total count" do
      text = "First paragraph.\n\nSecond paragraph.\n\nThird paragraph."
      results = Chunker.chunk_with_metadata(text, chunk_size: 20, overlap: 0)

      assert results != []
      total = length(results)

      Enum.each(Enum.with_index(results), fn {{_text, meta}, index} ->
        assert meta.chunk_index == index
        assert meta.total_chunks == total
      end)
    end

    test "single chunk has index 0 and total 1" do
      [{_text, meta}] = Chunker.chunk_with_metadata("Short text.")
      assert meta.chunk_index == 0
      assert meta.total_chunks == 1
    end

    test "returns empty list for empty text" do
      assert Chunker.chunk_with_metadata("") == []
    end
  end
end
