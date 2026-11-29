defmodule ExSemanticSearch.FileParser.Markdown do
  @moduledoc """
  Splits plain text or Markdown into blocks: `#`-style headings and
  blank-line-separated paragraphs. Lines inside a paragraph are joined, so
  hard-wrapped text reads as one paragraph.
  """

  alias ExSemanticSearch.FileParser.Xhtml

  @heading ~r/^(\#{1,6})\s+(.+?)\s*#*\s*$/u

  @doc "Returns the blocks of `text`."
  @spec blocks(String.t()) :: [map()]
  def blocks(text) when is_binary(text) do
    text
    |> String.split(~r/\r?\n/u)
    |> Enum.reduce({[], []}, &line/2)
    |> flush()
    |> elem(0)
    |> Enum.reverse()
  end

  defp line(line, {blocks, paragraph}) do
    cond do
      match = Regex.run(@heading, line) ->
        [_, hashes, heading] = match
        {blocks, []} = flush({blocks, paragraph})
        {push(blocks, :heading, heading, String.length(hashes)), []}

      String.trim(line) == "" ->
        flush({blocks, paragraph})

      true ->
        {blocks, [line | paragraph]}
    end
  end

  defp flush({blocks, []}), do: {blocks, []}

  defp flush({blocks, paragraph}) do
    text = paragraph |> Enum.reverse() |> Enum.join("\n")
    {push(blocks, :text, text, nil), []}
  end

  defp push(blocks, type, text, level) do
    case Xhtml.clean(text) do
      "" -> blocks
      text -> [%{type: type, text: text, level: level, page: nil} | blocks]
    end
  end
end
