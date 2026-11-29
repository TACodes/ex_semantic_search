defmodule ExSemanticSearch.Chunker do
  @moduledoc """
  Builds search chunks from parsed document blocks.

  * **Sections:** headings split the document into sections. A chunk never
    spans two sections, and records its section's heading path
    (e.g. `"Chapter IV › Article 33"`).
  * **Token budget:** sizes are measured in model tokens, not characters.
    Paragraphs are packed into chunks of about `:target_tokens`; a paragraph
    longer than that is split at sentence boundaries, and a sentence longer
    than that at word boundaries.
  * **Overlap:** each chunk after the first in a section starts with the last
    sentences (up to `:overlap_tokens`) of the previous chunk.
  * **Hard limit:** the text that gets embedded — document title, heading
    path and chunk text, see `embed_text/3` — never exceeds `:max_tokens`, so
    the embedding model never silently cuts a chunk short.
  * **Pages:** each chunk records the first and last page of its own text.

  Token counts come from `:token_counter`, a function from a list of strings
  to a list of counts. The application passes the embedding model's
  tokenizer; the default is an estimate of 4 characters per token.
  """

  require Logger
  alias ExSemanticSearch.FileParser

  @config Application.compile_env(:ex_semantic_search, __MODULE__, [])
  @default_target Keyword.get(@config, :target_tokens, 300)
  @default_overlap Keyword.get(@config, :overlap_tokens, 45)
  @default_max Keyword.get(@config, :max_tokens, 510)

  # A trailing chunk smaller than this share of the target is merged into the
  # previous one when the result still fits
  @small_tail_share 0.3
  @max_heading_levels 3
  @max_heading_length 120

  # Sentence boundary: [.!?] + whitespace + an uppercase letter, digit, quote
  # or bracket, unless the period ends a common abbreviation or an initial
  # ("Dr. Smith", "U.S. Army", "e.g. this").
  @sentence_split ~r/(?<!\b(?:Mr|Mrs|Ms|Dr|Prof|Sr|Jr|St|vs|etc|Inc|Ltd|Corp|Co|Gen|Gov|Sgt|Cpl|Pvt|Rev|Vol|Dept|Est|No|Fig|Lt|Col|Maj|Capt|Mt|Ft|al|approx|i\.e|e\.g|[A-Za-z])\.)(?<=[.!?])\s+(?=[A-Z0-9"'“‘\(\[])/u

  @type chunk :: %{
          text: String.t(),
          embed_text: String.t(),
          heading: String.t() | nil,
          page_start: pos_integer() | nil,
          page_end: pos_integer() | nil,
          chunk_index: non_neg_integer(),
          token_count: non_neg_integer()
        }

  @doc """
  Chunks parsed blocks (see `ExSemanticSearch.FileParser`).

  ## Options

    * `:title` - document title, included in `embed_text`
    * `:target_tokens` - preferred chunk size (default #{@default_target})
    * `:overlap_tokens` - overlap with the previous chunk (default #{@default_overlap})
    * `:max_tokens` - hard limit for `embed_text` (default #{@default_max})
    * `:token_counter` - `([String.t()] -> [non_neg_integer()])`

  """
  @spec chunk_blocks([FileParser.block()], keyword()) :: [chunk()]
  def chunk_blocks(blocks, opts \\ []) when is_list(blocks) do
    cfg = config(opts)

    blocks
    |> sections()
    |> Enum.flat_map(&chunk_section(&1, cfg))
    |> enforce_max(cfg)
    |> Enum.with_index(fn chunk, index -> Map.put(chunk, :chunk_index, index) end)
    |> tap(&Logger.debug("Chunked #{length(blocks)} blocks into #{length(&1)} chunks"))
  end

  @doc """
  Chunks plain text or Markdown and returns the chunk texts. Accepts the
  same options as `chunk_blocks/2`.
  """
  @spec chunk(String.t(), keyword()) :: [String.t()]
  def chunk(text, opts \\ []) when is_binary(text) do
    text
    |> FileParser.parse_text()
    |> Map.fetch!(:blocks)
    |> chunk_blocks(opts)
    |> Enum.map(& &1.text)
  end

  @doc """
  The text that is embedded for a chunk: a short context header (document
  title and section heading) followed by the chunk text. The header helps the
  model place short passages ("The term is five years") in context.
  """
  @spec embed_text(String.t() | nil, String.t() | nil, String.t()) :: String.t()
  def embed_text(title, heading, text) do
    case Enum.reject([title, heading], &(&1 in [nil, ""])) do
      [] -> text
      parts -> Enum.join(parts, " — ") <> "\n" <> text
    end
  end

  @doc "Splits text into sentences."
  @spec sentences(String.t()) :: [String.t()]
  def sentences(text), do: String.split(text, @sentence_split, trim: true)

  @doc "Estimates the token count of each text at 4 characters per token."
  @spec estimate_tokens([String.t()]) :: [non_neg_integer()]
  def estimate_tokens(texts), do: Enum.map(texts, &max(div(String.length(&1) + 3, 4), 1))

  # --- Options ------------------------------------------------------------------

  defp config(opts) do
    cfg = %{
      title: Keyword.get(opts, :title),
      target: Keyword.get(opts, :target_tokens, @default_target),
      overlap: Keyword.get(opts, :overlap_tokens, @default_overlap),
      max: Keyword.get(opts, :max_tokens, @default_max),
      count: Keyword.get(opts, :token_counter) || (&estimate_tokens/1)
    }

    cond do
      cfg.target < 1 ->
        raise ArgumentError, "target_tokens must be >= 1, got: #{cfg.target}"

      cfg.overlap < 0 ->
        raise ArgumentError, "overlap_tokens must be >= 0, got: #{cfg.overlap}"

      cfg.overlap >= cfg.target ->
        raise ArgumentError,
              "overlap_tokens must be < target_tokens, got: #{cfg.overlap} >= #{cfg.target}"

      cfg.max < cfg.target ->
        raise ArgumentError, "max_tokens must be >= target_tokens"

      true ->
        cfg
    end
  end

  # --- Sections -----------------------------------------------------------------

  # Returns [{heading_path | nil, [text_block]}], dropping headings that have
  # no text under them before the next heading.
  defp sections(blocks) do
    {sections, stack, current} =
      Enum.reduce(blocks, {[], [], []}, fn
        %{type: :heading} = block, {sections, stack, current} ->
          sections = close_section(sections, stack, current)
          level = block.level || 1
          stack = Enum.reject(stack, fn {l, _} -> l >= level end) ++ [{level, block.text}]
          {sections, stack, []}

        block, {sections, stack, current} ->
          {sections, stack, [block | current]}
      end)

    sections |> close_section(stack, current) |> Enum.reverse()
  end

  defp close_section(sections, _stack, []), do: sections

  defp close_section(sections, stack, current),
    do: [{heading_path(stack), Enum.reverse(current)} | sections]

  defp heading_path([]), do: nil

  defp heading_path(stack) do
    stack
    |> Enum.take(-@max_heading_levels)
    |> Enum.map_join(" › ", fn {_level, text} -> String.slice(text, 0, @max_heading_length) end)
  end

  # --- Packing a section ----------------------------------------------------------

  defp chunk_section({heading, blocks}, cfg) do
    units = units(blocks, cfg)

    units
    |> pack(cfg)
    |> merge_small_tail(cfg)
    |> add_overlap(cfg)
    |> Enum.map(&build_chunk(&1, heading, cfg))
  end

  # A unit is a piece of one block that fits the target size. `block` tells
  # whether two units come from the same paragraph (joined by a space) or
  # different ones (joined by a blank line).
  defp units(blocks, cfg) do
    counts = cfg.count.(Enum.map(blocks, & &1.text))

    blocks
    |> Enum.zip(counts)
    |> Enum.with_index()
    |> Enum.flat_map(fn {{block, tokens}, index} ->
      pieces =
        if tokens <= cfg.target,
          do: [{block.text, tokens}],
          else: split_oversized(block.text, cfg)

      Enum.map(pieces, fn {text, tokens} ->
        %{text: text, tokens: tokens, page: block.page, block: index}
      end)
    end)
  end

  defp split_oversized(text, cfg) do
    sentences = sentences(text)

    sentences
    |> Enum.zip(cfg.count.(sentences))
    |> Enum.flat_map(fn
      {sentence, tokens} when tokens <= cfg.target -> [{sentence, tokens}]
      {sentence, tokens} -> split_words(sentence, tokens, cfg)
    end)
  end

  # Splits a run-on "sentence" (tables, lists without punctuation) into word
  # windows of roughly the target size
  defp split_words(text, tokens, cfg) do
    words = String.split(text, ~r/\s+/u, trim: true)
    parts = div(tokens + cfg.target - 1, cfg.target)
    per_part = max(div(length(words) + parts - 1, parts), 1)

    pieces = words |> Enum.chunk_every(per_part) |> Enum.map(&Enum.join(&1, " "))
    Enum.zip(pieces, cfg.count.(pieces))
  end

  # Greedily fills chunks up to the target size
  defp pack(units, cfg) do
    {chunks, current, _tokens} =
      Enum.reduce(units, {[], [], 0}, fn unit, {chunks, current, tokens} ->
        if current != [] and tokens + unit.tokens > cfg.target do
          {[Enum.reverse(current) | chunks], [unit], unit.tokens}
        else
          {chunks, [unit | current], tokens + unit.tokens}
        end
      end)

    chunks = if current == [], do: chunks, else: [Enum.reverse(current) | chunks]
    Enum.reverse(chunks)
  end

  defp merge_small_tail(chunks, cfg) when length(chunks) >= 2 do
    {init, [prev, last]} = Enum.split(chunks, -2)
    last_tokens = sum_tokens(last)

    if last_tokens < cfg.target * @small_tail_share and
         sum_tokens(prev) + last_tokens <= cfg.target + cfg.overlap do
      init ++ [prev ++ last]
    else
      chunks
    end
  end

  defp merge_small_tail(chunks, _cfg), do: chunks

  defp sum_tokens(units), do: Enum.reduce(units, 0, &(&1.tokens + &2))

  # Pairs each chunk's units with the overlap taken from the previous chunk
  defp add_overlap([], _cfg), do: []

  defp add_overlap([first | rest], cfg) do
    {tail, _prev} =
      Enum.map_reduce(rest, first, fn units, prev ->
        {{overlap(prev, cfg), units}, units}
      end)

    [{nil, first} | tail]
  end

  defp overlap(_prev_units, %{overlap: 0}), do: nil

  defp overlap(prev_units, cfg) do
    last = List.last(prev_units)
    sentences = last.text |> sentences() |> Enum.reverse()
    counts = cfg.count.(sentences)

    {picked, _} =
      sentences
      |> Enum.zip(counts)
      |> Enum.reduce_while({[], 0}, fn {sentence, tokens}, {picked, total} ->
        if total + tokens <= cfg.overlap,
          do: {:cont, {[sentence | picked], total + tokens}},
          else: {:halt, {picked, total}}
      end)

    case picked do
      [] -> nil
      sentences -> %{text: Enum.join(sentences, " "), block: last.block}
    end
  end

  defp build_chunk({overlap, units}, heading, cfg) do
    body = join_units(units)

    text =
      case overlap do
        nil -> body
        %{block: block} = o -> o.text <> separator(block, hd(units).block) <> body
      end

    pages = units |> Enum.map(& &1.page) |> Enum.reject(&is_nil/1)

    %{
      text: text,
      embed_text: embed_text(cfg.title, heading, text),
      heading: heading,
      page_start: Enum.min(pages, fn -> nil end),
      page_end: Enum.max(pages, fn -> nil end),
      body: body
    }
  end

  defp join_units([first | rest]) do
    {text, _} =
      Enum.reduce(rest, {first.text, first.block}, fn unit, {text, block} ->
        {text <> separator(block, unit.block) <> unit.text, unit.block}
      end)

    text
  end

  defp separator(block, block), do: " "
  defp separator(_, _), do: "\n\n"

  # --- Hard limit ---------------------------------------------------------------

  # Measures what will actually be embedded. Over the limit: drop the overlap,
  # then halve the text until it fits. Rare, since units fit the target.
  defp enforce_max(chunks, cfg) do
    counts = cfg.count.(Enum.map(chunks, & &1.embed_text))

    chunks
    |> Enum.zip(counts)
    |> Enum.flat_map(fn
      {chunk, tokens} when tokens <= cfg.max -> [finish(chunk, tokens)]
      {chunk, _tokens} -> shrink(%{chunk | text: chunk.body}, cfg)
    end)
  end

  defp shrink(chunk, cfg) do
    embed = embed_text(cfg.title, chunk.heading, chunk.text)
    [tokens] = cfg.count.([embed])
    words = String.split(chunk.text, ~r/\s+/u, trim: true)

    cond do
      tokens <= cfg.max ->
        [finish(%{chunk | embed_text: embed}, tokens)]

      length(words) <= 1 ->
        # A single enormous "word": nothing sensible to split on; let the
        # model truncate it rather than loop
        [finish(%{chunk | embed_text: embed}, tokens)]

      true ->
        {left, right} = Enum.split(words, div(length(words), 2))

        Enum.flat_map([left, right], fn part ->
          shrink(%{chunk | text: Enum.join(part, " ")}, cfg)
        end)
    end
  end

  defp finish(chunk, tokens) do
    chunk |> Map.delete(:body) |> Map.put(:token_count, tokens)
  end
end
