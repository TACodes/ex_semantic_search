defmodule ExSemanticSearch.FileParser.Headings do
  @moduledoc """
  Finds section headings in documents that have no heading markup.

  Contracts, regulations and reports converted to PDF or plain text usually
  keep their numbered headings only as text: "6 Term and Termination",
  "Section 4. Payment", "ARTICLE XII Governing Law", "Item 1A. Risk Factors".
  Without them, chunks run across sections and their headings can't give
  context. Such lines become headings, with a level from their numbering
  ("6" → 2, "6.1" → 3).

  Only documents without any heading are changed, and only short lines whose
  text reads like a title (most longer words capitalised), so a numbered list
  item such as "1. Supplier shall deliver the goods" stays text.
  """

  @numbered ~r/^(?:(?i:article|section|part|chapter|item|schedule|exhibit|annex|appendix|clause)\s+)?([0-9]{1,3}[A-Z]?(?:\.[0-9]{1,3})*|[IVXLC]{1,7})\.?\s+(\p{Lu}[^.!?]{0,100}?)[.:]?$/u
  @max_length 120
  @max_words 14
  @min_capitalized_share 0.6

  @doc "Turns numbered title lines into headings, unless the document already has headings."
  @spec infer([map()]) :: [map()]
  def infer(blocks) do
    if Enum.any?(blocks, &(&1.type == :heading)),
      do: blocks,
      else: Enum.map(blocks, &maybe_heading/1)
  end

  defp maybe_heading(%{type: :text, text: text} = block) do
    with true <- String.length(text) <= @max_length,
         [_, number, title] <- Regex.run(@numbered, text),
         true <- title_like?(title) do
      %{block | type: :heading, level: level(number)}
    else
      _ -> block
    end
  end

  defp maybe_heading(block), do: block

  defp title_like?(title) do
    words = String.split(title)
    significant = Enum.filter(words, &(String.length(&1) > 3))

    length(words) <= @max_words and
      (significant == [] or
         Enum.count(significant, &capitalized?/1) / length(significant) >= @min_capitalized_share)
  end

  defp capitalized?(word), do: Regex.match?(~r/^\p{Lu}/u, word)

  # "6" -> 2, "6.1" -> 3, "6.1.2" -> 4; Roman numerals -> 2
  defp level(number) do
    if Regex.match?(~r/^[0-9]/, number),
      do: min(length(String.split(number, ".")) + 1, 6),
      else: 2
  end
end
