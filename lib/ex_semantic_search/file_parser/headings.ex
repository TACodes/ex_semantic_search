defmodule ExSemanticSearch.FileParser.Headings do
  @moduledoc """
  Finds section headings in documents that have no heading markup.

  Contracts, regulations and reports converted to PDF or plain text usually
  keep their numbered headings only as text: "6 Term and Termination",
  "Section 4. Payment", "ARTICLE XII Governing Law", "Item 1A. Risk Factors",
  "Appendix B — Pricing", "A.2 Length".
  Without them, chunks run across sections and their headings can't give
  context. Such lines become headings, with a level from their numbering
  ("6" → 2, "6.1" → 3).

  Every document is laid out differently, so the goal is to help where the
  structure is clear and change nothing where it isn't. A wrong heading
  does more harm than a missing one, so a line only becomes a heading when:

    * the document has no heading markup of its own;
    * the line is short, starts with a section number and reads like a title
      (most longer words capitalised), so a numbered list item such as
      "1. Supplier shall deliver the goods" stays text;
    * its number fits the document's numbering: the section numbers of all
      such lines, in document order, must mostly increase (1, 2, 2.1, 3 /
      Article I, II, III). Numbering may start again at 1 or I, as it does
      in schedules and exhibits attached to a contract or report. Lines that
      break the order — chart labels, page numbers, list items — stay text,
      and if too few lines fit the order the document gets no inferred
      headings at all;
    * it has a few lines of text of its own, or is the parent of a
      sub-section that has ("4 Setup" followed by "4.1 Data"). Entries of a
      table of contents or an index have none, so they stay text, and a
      wrong heading can't cut a section into fragments.

  Can be turned off with
  `config :ex_semantic_search, ExSemanticSearch.FileParser.Headings, enabled: false`.
  """

  # "Section 4.", "ARTICLE XII", "Item 1A.", "A.2", "Appendix B —": keyword, number, separator
  @number_prefix "^(?:(?<keyword>(?i:article|section|part|chapter|item|schedule|exhibit|annex|appendix|attachment|clause))\\s+)?(?<number>[0-9]{1,3}[A-Z]?(?:\\.[0-9]{1,3})*|[A-Z](?:\\.[0-9]{1,3})+|[IVXLC]{1,7}|[A-Z])(?:\\s*[.:—–-]\\s*|\\s+)"
  # A heading on its own line: "6 Term and Termination."
  # A title may contain a full stop not followed by a space ("U.S. Government"),
  # and a run-in title doesn't end at an initial ("U.S. ")
  @title_char "(?:[^.!?]|\\.(?=\\S)|(?<=\\b\\p{Lu})\\.\\s)"
  @numbered Regex.compile!(
              @number_prefix <> "(?<title>\\p{Lu}" <> @title_char <> "{0,100}?)[.:]?$",
              "u"
            )
  # A run-in heading that starts a paragraph, as contracts often have:
  # "7 Indemnification and Insurance. 7.1 Each Party will defend ..."
  @run_in Regex.compile!(
            @number_prefix <>
              "(?<title>\\p{Lu}" <> @title_char <> "{0,80}?)(?<!\\b\\p{Lu})\\.\\s+(?<rest>\\S.*)$",
            "us"
          )
  @max_run_in_words 8
  # After these words a single letter names an attachment ("Appendix C"), not
  # a Roman numeral
  @lettered_keywords ~w(schedule exhibit annex appendix attachment)
  # Lettered attachments ("Appendix A", "A.1") sort after all numbered sections
  @letter_offset 1000
  @max_length 120
  @max_words 14
  @min_capitalized_share 0.6

  # A document gets inferred headings only if at least this many candidate
  # lines, and this share of all candidates, follow its numbering
  @min_headings 3
  @min_ordered_share 0.75
  # Text a heading needs under it before the next candidate: more than a
  # page number or a "None."
  @min_section_chars 80

  @roman %{?I => 1, ?V => 5, ?X => 10, ?L => 50, ?C => 100}

  @doc "Whether heading inference is enabled (read at runtime)."
  @spec enabled?() :: boolean()
  def enabled? do
    :ex_semantic_search
    |> Application.get_env(__MODULE__, [])
    |> Keyword.get(:enabled, true)
  end

  @doc "Turns numbered title lines into headings, unless the document already has headings."
  @spec infer([map()]) :: [map()]
  def infer(blocks) do
    if enabled?() and not Enum.any?(blocks, &(&1.type == :heading)),
      do: promote(blocks),
      else: blocks
  end

  defp promote(blocks) do
    candidates =
      blocks
      |> Enum.with_index()
      |> Enum.flat_map(fn {block, index} ->
        case candidate(block) do
          nil -> []
          candidate -> [Map.put(candidate, :index, index)]
        end
      end)
      |> with_own_text(blocks)

    ordered = longest_ordered(candidates)

    if length(ordered) >= @min_headings and
         length(ordered) >= @min_ordered_share * length(candidates),
       do: mark_headings(blocks, Map.new(ordered, &{&1.index, &1})),
       else: blocks
  end

  # A run-in heading is split off its paragraph: heading, then the rest as text
  defp mark_headings(blocks, accepted) do
    blocks
    |> Enum.with_index()
    |> Enum.flat_map(fn {block, index} ->
      case accepted do
        %{^index => %{rest: nil, level: level}} ->
          [%{block | type: :heading, level: level}]

        %{^index => %{rest: rest, level: level, heading: heading}} ->
          [%{block | type: :heading, text: heading, level: level}, %{block | text: rest}]

        _ ->
          [block]
      end
    end)
  end

  defp candidate(%{type: :text, text: text}) do
    if String.length(text) <= @max_length and Regex.match?(@numbered, text),
      do: numbered_candidate(Regex.named_captures(@numbered, text), nil),
      else: run_in_candidate(text)
  end

  defp candidate(_block), do: nil

  defp run_in_candidate(text) do
    with %{"title" => title, "rest" => rest} = captures <- Regex.named_captures(@run_in, text),
         true <- length(String.split(title)) <= @max_run_in_words,
         candidate when candidate != nil <- numbered_candidate(captures, rest) do
      heading =
        text |> String.slice(0, String.length(text) - String.length(rest)) |> String.trim()

      %{candidate | heading: String.trim_trailing(heading, ".")}
    else
      _ -> nil
    end
  end

  defp numbered_candidate(%{"keyword" => keyword, "number" => number, "title" => title}, rest) do
    with {:ok, key} <- sort_key(number, String.downcase(keyword)),
         true <- title_like?(title) do
      # "6" -> 2, "6.1" -> 3, "A.1" -> 3, "Article XII" -> 2
      %{key: key, level: min(length(key) + 1, 6), title: title, rest: rest, heading: nil}
    else
      _ -> nil
    end
  end

  defp title_like?(title) do
    words = String.split(title)
    significant = Enum.filter(words, &(String.length(&1) > 3))

    length(words) <= @max_words and
      (significant == [] or
         Enum.count(significant, &capitalized?/1) / length(significant) >= @min_capitalized_share)
  end

  defp capitalized?(word), do: Regex.match?(~r/^\p{Lu}/u, word)

  # --- Numbering order -----------------------------------------------------------

  # A key that sorts section numbers in reading order:
  # "4" < "4.1" < "4.1.2" < "4.2" < "5" and "1" < "1A" < "1B" < "2".
  # Roman numerals count as their value, so "Article II" sits between 1.x and
  # 2.x; lettered attachments ("Appendix A", "A.1") come after every numbered
  # section. A bare letter needs a word such as "Appendix" before it.
  defp sort_key(number, keyword) do
    [head | rest] = String.split(number, ".")
    subsections = Enum.map(rest, &{String.to_integer(&1), ""})

    cond do
      Regex.match?(~r/^[0-9]/, head) ->
        {:ok, [Integer.parse(head) | subsections]}

      rest != [] ->
        {:ok, [letter(head) | subsections]}

      String.length(head) == 1 and (keyword in @lettered_keywords or not roman?(head)) ->
        if keyword == "", do: :error, else: {:ok, [letter(head)]}

      true ->
        {:ok, [{roman_value(head), ""}]}
    end
  end

  defp letter(<<char>>), do: {@letter_offset + char - ?A + 1, ""}

  defp roman?(text), do: Regex.match?(~r/^[IVXLC]+$/, text)

  defp roman_value(numeral) do
    {total, _largest} =
      numeral
      |> String.to_charlist()
      |> Enum.reverse()
      |> Enum.reduce({0, 0}, fn char, {total, largest} ->
        value = Map.fetch!(@roman, char)
        if value < largest, do: {total - value, largest}, else: {total + value, value}
      end)

    total
  end

  # Keeps candidates followed by at least @min_section_chars of text before
  # the next candidate, and parents whose next candidate is a kept
  # sub-section. Walks backwards so a parent sees its child's verdict.
  defp with_own_text(candidates, blocks) do
    # prefix[k] = characters in blocks 0..k-1
    prefix =
      blocks
      |> Enum.scan(0, &(String.length(&1.text) + &2))
      |> then(&List.to_tuple([0 | &1]))

    stops = Enum.map(tl(candidates ++ [nil]), &if(&1, do: &1.index, else: length(blocks)))

    {kept, _next} =
      candidates
      |> Enum.zip(stops)
      |> Enum.reverse()
      |> Enum.reduce({[], nil}, fn {candidate, stop}, {kept, next_kept} ->
        # A run-in heading's own text starts in its paragraph
        own_text =
          elem(prefix, stop) - elem(prefix, candidate.index + 1) +
            String.length(candidate.rest || "")

        if own_text >= @min_section_chars or sub_section?(next_kept, candidate),
          do: {[candidate | kept], candidate},
          else: {kept, nil}
      end)

    kept
  end

  defp sub_section?(nil, _parent), do: false

  defp sub_section?(child, parent),
    do: length(child.key) > length(parent.key) and List.starts_with?(child.key, parent.key)

  # The longest chain of candidates, in document order, in which each number
  # is greater than the one before or starts the numbering again ("1", "I").
  # Returns the chain's candidates in order. O(n²), and n is small: only
  # candidates with text of their own get here.
  defp longest_ordered([]), do: []

  defp longest_ordered(candidates) do
    candidates = List.to_tuple(candidates)
    last = tuple_size(candidates) - 1

    # chains: i -> {length of the longest chain ending at i, previous i}
    chains =
      Enum.reduce(0..last, %{}, fn i, chains ->
        Map.put(chains, i, best_chain(candidates, chains, i))
      end)

    {end_index, _} = Enum.max_by(chains, fn {i, {length, _}} -> {length, i} end)

    end_index
    |> Stream.unfold(fn
      nil -> nil
      i -> {elem(candidates, i), elem(chains[i], 1)}
    end)
    |> Enum.reverse()
  end

  # The longest chain that candidate i can extend: any earlier one if i
  # restarts the numbering, otherwise one ending in a smaller number
  defp best_chain(candidates, chains, i) do
    candidate = elem(candidates, i)
    restart? = candidate.key == [{1, ""}]

    Enum.reduce(0..(i - 1)//1, {1, nil}, fn j, {length, _previous} = best ->
      {length_j, _} = chains[j]
      fits? = restart? or elem(candidates, j).key < candidate.key
      if fits? and length_j + 1 > length, do: {length_j + 1, j}, else: best
    end)
  end
end
