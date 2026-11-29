defmodule ExSemanticSearch.ChunkerTest do
  use ExUnit.Case, async: true

  alias ExSemanticSearch.Chunker

  # Token counts default to an estimate of 4 characters per token, which
  # keeps these tests independent of the model

  defp text_block(text, page \\ nil), do: %{type: :text, text: text, level: nil, page: page}
  defp heading(text, level), do: %{type: :heading, text: text, level: level, page: nil}

  defp sentence(i), do: "Sentence number #{i} talks about topic #{i} in some detail."

  describe "chunk/2" do
    test "returns a single chunk for short text" do
      assert Chunker.chunk("This is a short piece of text.") == ["This is a short piece of text."]
    end

    test "returns no chunks for empty or blank text" do
      assert Chunker.chunk("") == []
      assert Chunker.chunk("   \n\n   ") == []
    end

    test "keeps short paragraphs together, separated by a blank line" do
      assert [chunk] = Chunker.chunk("First paragraph.\n\nSecond paragraph.")
      assert chunk == "First paragraph.\n\nSecond paragraph."
    end

    test "joins hard-wrapped lines of a paragraph" do
      assert Chunker.chunk("A line that wraps\nonto the next line.") ==
               ["A line that wraps onto the next line."]
    end

    test "splits long text into chunks within the token budget" do
      text = Enum.map_join(1..60, " ", &sentence/1)
      chunks = Chunker.chunk(text, target_tokens: 50, overlap_tokens: 0, max_tokens: 60)

      assert length(chunks) > 1
      assert Enum.all?(chunks, &(hd(Chunker.estimate_tokens([&1])) <= 60))
    end

    test "never splits inside a word" do
      text = String.duplicate("longword ", 300)
      chunks = Chunker.chunk(text, target_tokens: 40, overlap_tokens: 0, max_tokens: 50)

      assert length(chunks) > 1

      for chunk <- chunks, word <- String.split(chunk) do
        assert word == "longword"
      end
    end

    test "splits at sentence boundaries but not after abbreviations" do
      assert Chunker.sentences("Dr. Smith met Mr. Jones. They discussed the U.S. economy.") ==
               ["Dr. Smith met Mr. Jones.", "They discussed the U.S. economy."]
    end

    test "splits before sentences that open with a typographic quote" do
      assert Chunker.sentences("Alpha beta gamma. “Delta epsilon zeta.”") ==
               ["Alpha beta gamma.", "“Delta epsilon zeta.”"]
    end

    test "rejects invalid options" do
      assert_raise ArgumentError, ~r/overlap_tokens must be < target_tokens/, fn ->
        Chunker.chunk("text", target_tokens: 10, overlap_tokens: 10)
      end

      assert_raise ArgumentError, ~r/target_tokens must be >= 1/, fn ->
        Chunker.chunk("text", target_tokens: 0)
      end
    end
  end

  describe "chunk_blocks/2 overlap" do
    test "starts each later chunk with the last sentence(s) of the previous one" do
      blocks = [text_block(Enum.map_join(1..40, " ", &sentence/1))]

      [first, second | _] =
        Chunker.chunk_blocks(blocks, target_tokens: 60, overlap_tokens: 20, max_tokens: 100)

      last_sentence = first.text |> Chunker.sentences() |> List.last()
      assert String.starts_with?(second.text, last_sentence)
    end

    test "never carries text over into another section" do
      blocks = [
        heading("Termination", 2),
        text_block(Enum.map_join(1..30, " ", &sentence/1)),
        heading("Payment", 2),
        text_block("Invoices are due within thirty days.")
      ]

      chunks =
        Chunker.chunk_blocks(blocks, target_tokens: 60, overlap_tokens: 20, max_tokens: 100)

      payment = Enum.find(chunks, &(&1.heading == "Payment"))

      assert payment.text == "Invoices are due within thirty days."
    end
  end

  describe "chunk_blocks/2 headings and pages" do
    test "records the heading path and keeps heading lines out of the text" do
      blocks = [
        heading("Agreement", 1),
        heading("Termination", 2),
        text_block("Either party may terminate with notice."),
        heading("Payment", 2),
        text_block("Invoices are due within thirty days.")
      ]

      assert [termination, payment] = Chunker.chunk_blocks(blocks)
      assert termination.heading == "Agreement › Termination"
      assert termination.text == "Either party may terminate with notice."
      assert payment.heading == "Agreement › Payment"
    end

    test "a deeper heading is replaced by a sibling at the same level" do
      blocks = [
        heading("Chapter 1", 1),
        heading("Section A", 2),
        heading("Detail", 3),
        text_block("Deep text."),
        heading("Section B", 2),
        text_block("Sibling text.")
      ]

      assert ["Chapter 1 › Section A › Detail", "Chapter 1 › Section B"] =
               blocks |> Chunker.chunk_blocks() |> Enum.map(& &1.heading)
    end

    test "records the page range of the chunk's own text" do
      blocks = [text_block("On page one.", 1), text_block("On page two.", 2)]
      assert [chunk] = Chunker.chunk_blocks(blocks)
      assert {chunk.page_start, chunk.page_end} == {1, 2}

      assert [%{page_start: nil, page_end: nil}] = Chunker.chunk_blocks([text_block("No pages.")])
    end

    test "numbers chunks in document order" do
      blocks = [text_block(Enum.map_join(1..40, " ", &sentence/1))]
      chunks = Chunker.chunk_blocks(blocks, target_tokens: 50, overlap_tokens: 0)

      assert Enum.map(chunks, & &1.chunk_index) == Enum.to_list(0..(length(chunks) - 1))
    end
  end

  describe "chunk_blocks/2 embed text and token limit" do
    test "embed_text starts with the title and heading" do
      blocks = [heading("Termination", 2), text_block("Notice is required.")]
      assert [chunk] = Chunker.chunk_blocks(blocks, title: "Supply Agreement")

      assert chunk.embed_text == "Supply Agreement — Termination\nNotice is required."
      assert chunk.text == "Notice is required."
    end

    test "the embedded text including the header stays within max_tokens" do
      title = String.duplicate("Long Title ", 10)
      blocks = [heading("Section", 1), text_block(Enum.map_join(1..80, " ", &sentence/1))]

      chunks =
        Chunker.chunk_blocks(blocks,
          title: title,
          target_tokens: 100,
          overlap_tokens: 20,
          max_tokens: 110
        )

      assert length(chunks) > 1

      for chunk <- chunks do
        assert chunk.token_count == hd(Chunker.estimate_tokens([chunk.embed_text]))
        assert chunk.token_count <= 110
      end
    end

    test "uses the given token counter" do
      counter = fn texts -> Enum.map(texts, &length(String.split(&1))) end
      blocks = [text_block(Enum.map_join(1..30, " ", fn i -> "word#{i}." end))]

      chunks =
        Chunker.chunk_blocks(blocks,
          token_counter: counter,
          target_tokens: 10,
          overlap_tokens: 0,
          max_tokens: 10
        )

      assert length(chunks) == 3
      assert Enum.all?(chunks, &(&1.token_count == 10))
    end
  end
end
