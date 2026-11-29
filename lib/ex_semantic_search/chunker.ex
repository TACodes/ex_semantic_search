defmodule ExSemanticSearch.Chunker do
  @moduledoc """
  Splits text into overlapping chunks suitable for embedding.

  Uses a multi-pass strategy: section splitting (markdown headings),
  paragraph splitting, sentence-aware splitting for oversized segments,
  and configurable overlap for cross-chunk context continuity.
  """

  require Logger

  @default_chunk_size Application.compile_env(
                        :ex_semantic_search,
                        [__MODULE__, :chunk_size],
                        1000
                      )
  @default_overlap Application.compile_env(:ex_semantic_search, [__MODULE__, :overlap], 200)

  # Sentence boundary regex with three components:
  #
  # 1. Negative lookbehind: NOT preceded by a common abbreviation and its period
  #    (Mr., Mrs., Dr., Prof., etc.), Latin abbreviations (i.e., e.g., al.,
  #    approx.), or single-letter initials — prevents splitting "Dr. Smith" or
  #    "U.S. Army".
  #
  # 2. Positive lookbehind + whitespace: preceded by sentence-ending punctuation
  #    [.!?] followed by one or more whitespace characters.
  #
  # 3. Positive lookahead: followed by an uppercase letter, digit, or opening
  #    quote (straight or typographic) or bracket — the start of a new sentence.
  @sentence_split ~r/(?<!\b(?:Mr|Mrs|Ms|Dr|Prof|Sr|Jr|St|vs|etc|Inc|Ltd|Corp|Co|Gen|Gov|Sgt|Cpl|Pvt|Rev|Vol|Dept|Est|No|Fig|Lt|Col|Maj|Capt|Mt|Ft|al|approx|i\.e|e\.g|[A-Za-z])\.)(?<=[.!?])\s+(?=[A-Z0-9"'“‘\(\[])/u

  @doc """
  Splits text into overlapping chunks suitable for embedding.

  ## Options

    * `:chunk_size` - maximum characters per chunk (default: 1000)
    * `:overlap` - characters of overlap between consecutive chunks (default: 200)

  """
  @spec chunk(String.t(), keyword()) :: [String.t()]
  def chunk(text, opts \\ []) when is_binary(text) do
    chunk_size = Keyword.get(opts, :chunk_size, @default_chunk_size)
    overlap = Keyword.get(opts, :overlap, @default_overlap)

    if chunk_size < 1,
      do: raise(ArgumentError, "chunk_size must be >= 1, got: #{chunk_size}")

    if overlap < 0,
      do: raise(ArgumentError, "overlap must be >= 0, got: #{overlap}")

    if overlap >= chunk_size,
      do:
        raise(
          ArgumentError,
          "overlap must be < chunk_size, got overlap: #{overlap}, chunk_size: #{chunk_size}"
        )

    text
    |> split_by_sections()
    |> Enum.flat_map(fn {heading, body} ->
      body
      |> split_paragraphs()
      |> split_long_segments(chunk_size)
      |> merge_small_segments(chunk_size, "\n\n")
      |> prepend_heading(heading, chunk_size)
    end)
    |> apply_overlap(overlap)
    |> Enum.reject(&(String.trim(&1) == ""))
    |> tap(fn chunks -> Logger.debug("Chunked text into #{length(chunks)} chunks") end)
  end

  defp split_by_sections(text) do
    parts = Regex.split(~r/(?=^\#{1,6}\s)/m, text, trim: true)

    Enum.map(parts, fn part ->
      case Regex.run(~r/^(\#{1,6}\s.+?)(?:\n|$)/m, part) do
        [_, heading] ->
          body = String.replace_prefix(part, heading, "") |> String.trim()
          {String.trim(heading), body}

        nil ->
          {nil, String.trim(part)}
      end
    end)
  end

  defp prepend_heading(chunks, nil, _chunk_size), do: chunks

  defp prepend_heading(chunks, heading, chunk_size) do
    heading_len = String.length(heading) + 1

    Enum.map(chunks, fn chunk ->
      candidate = heading <> "\n" <> chunk

      if String.length(candidate) <= chunk_size + heading_len do
        candidate
      else
        chunk
      end
    end)
  end

  defp split_paragraphs(text) do
    String.split(text, ~r/\n\n+/, trim: true)
  end

  defp split_long_segments(segments, chunk_size) do
    Enum.flat_map(segments, fn segment ->
      if String.length(segment) > chunk_size do
        split_by_sentences(segment, chunk_size)
      else
        [segment]
      end
    end)
  end

  defp split_by_sentences(text, chunk_size) do
    sentences = String.split(text, @sentence_split, trim: true)

    sentences
    |> merge_small_segments(chunk_size, " ")
    |> Enum.flat_map(fn segment ->
      if String.length(segment) > chunk_size do
        split_by_size(segment, chunk_size)
      else
        [segment]
      end
    end)
  end

  defp split_by_size(text, chunk_size) do
    words = String.split(text, ~r/\s+/, trim: true)

    words
    |> Enum.reduce([""], fn word, [current | rest] ->
      candidate = if current == "", do: word, else: current <> " " <> word

      if String.length(candidate) <= chunk_size do
        [candidate | rest]
      else
        [word, current | rest]
      end
    end)
    |> Enum.reverse()
    |> Enum.reject(&(&1 == ""))
  end

  # Greedily joins consecutive segments with `separator` while they fit in chunk_size
  defp merge_small_segments(segments, chunk_size, separator) do
    segments
    |> Enum.reduce([], &merge_segment(&1, &2, chunk_size, separator))
    |> Enum.reverse()
  end

  defp merge_segment(segment, [], _chunk_size, _separator), do: [segment]

  defp merge_segment(segment, [head | tail] = acc, chunk_size, separator) do
    merged = head <> separator <> segment

    if String.length(merged) <= chunk_size do
      [merged | tail]
    else
      [segment | acc]
    end
  end

  defp apply_overlap([], _overlap), do: []

  defp apply_overlap([first | rest], overlap) do
    {chunks, _} =
      Enum.map_reduce(rest, first, fn chunk, prev ->
        overlap_text = trailing_sentences(prev, overlap)

        overlapped =
          if overlap_text != "" do
            overlap_text <> " " <> chunk
          else
            chunk
          end

        {overlapped, chunk}
      end)

    [first | chunks]
  end

  defp trailing_sentences(text, max_chars) do
    sentences =
      text
      |> String.split(@sentence_split)
      |> Enum.reverse()

    {selected, _} =
      Enum.reduce_while(sentences, {[], 0}, fn sentence, {acc, total} ->
        new_total = total + String.length(sentence)

        if new_total <= max_chars do
          {:cont, {[sentence | acc], new_total}}
        else
          {:halt, {acc, total}}
        end
      end)

    case selected do
      [] -> take_trailing_words(text, max_chars)
      sentences -> Enum.join(sentences, " ")
    end
  end

  defp take_trailing_words(text, max_chars) do
    text
    |> String.split(~r/\s+/)
    |> Enum.reverse()
    |> Enum.reduce_while({[], 0}, fn word, {acc, total} ->
      new_total = total + String.length(word) + 1

      if new_total <= max_chars do
        {:cont, {[word | acc], new_total}}
      else
        {:halt, {acc, total}}
      end
    end)
    |> elem(0)
    |> Enum.join(" ")
  end

  @doc """
  Chunks text and returns a list of `{chunk_text, metadata}` tuples.
  Metadata includes `:chunk_index` (0-based) and `:total_chunks`.
  Accepts the same options as `chunk/2`.
  """
  @spec chunk_with_metadata(String.t(), keyword()) :: [{String.t(), map()}]
  def chunk_with_metadata(text, opts \\ []) do
    chunks = chunk(text, opts)
    total = length(chunks)

    chunks
    |> Enum.with_index()
    |> Enum.map(fn {chunk_text, index} ->
      {chunk_text, %{chunk_index: index, total_chunks: total}}
    end)
  end
end
