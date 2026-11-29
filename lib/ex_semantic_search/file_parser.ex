defmodule ExSemanticSearch.FileParser do
  @moduledoc """
  Turns an uploaded file into structured text blocks.

  Office documents, PDF and HTML are extracted with ExtractousEx (Apache Tika)
  as XHTML, which keeps the structure: PDF pages (`<div class="page">`),
  headings (`<h1>`–`<h6>`) from Word, OpenDocument and HTML files, list items
  and table rows. Plain text and Markdown are parsed directly.

  The result is a list of blocks, each a heading or a paragraph-like piece of
  text, tagged with its page number where the format has pages. The chunker
  builds search chunks from these blocks.

  PDFs without a text layer are run through OCR when Tesseract is installed
  (see `ocr_available?/0`).
  """

  require Logger
  alias ExSemanticSearch.FileParser.{Docx, Headings, Markdown, Xhtml}

  @type block :: %{
          type: :heading | :text,
          text: String.t(),
          level: 1..6 | nil,
          page: pos_integer() | nil
        }

  @type parsed :: %{
          blocks: [block()],
          page_count: non_neg_integer() | nil,
          metadata: map()
        }

  @content_types %{
    ".pdf" => "application/pdf",
    ".docx" => "application/vnd.openxmlformats-officedocument.wordprocessingml.document",
    ".pptx" => "application/vnd.openxmlformats-officedocument.presentationml.presentation",
    ".doc" => "application/msword",
    ".odt" => "application/vnd.oasis.opendocument.text",
    ".rtf" => "application/rtf",
    ".html" => "text/html",
    ".htm" => "text/html",
    ".txt" => "text/plain",
    ".md" => "text/markdown"
  }

  @supported_extensions Map.keys(@content_types) |> Enum.sort()

  @max_text_length Application.compile_env(
                     :ex_semantic_search,
                     [__MODULE__, :max_text_length],
                     5_000_000
                   )

  # File signatures ("magic bytes") checked before anything is parsed
  @pdf_magic "%PDF"
  @zip_magic <<0x50, 0x4B, 0x03, 0x04>>
  @ole2_magic <<0xD0, 0xCF, 0x11, 0xE0, 0xA1, 0xB1, 0x1A, 0xE1>>
  @rtf_magic "{\\rtf"

  @doc "Supported file extensions (lowercase, with leading dot)."
  @spec supported_extensions() :: [String.t()]
  def supported_extensions, do: @supported_extensions

  @doc "MIME type for a supported extension."
  @spec content_type(String.t()) :: String.t()
  def content_type(extension),
    do: Map.get(@content_types, String.downcase(extension), "application/octet-stream")

  @doc "Maximum extracted text length, in characters."
  @spec max_text_length() :: pos_integer()
  def max_text_length, do: @max_text_length

  @doc "Lowercase extension of a filename, e.g. `\".pdf\"`."
  @spec extension(String.t()) :: String.t()
  def extension(filename), do: filename |> Path.extname() |> String.downcase()

  @doc "Whether Tesseract is installed, so scanned PDFs can be read with OCR."
  @spec ocr_available?() :: boolean()
  def ocr_available? do
    case :persistent_term.get({__MODULE__, :ocr}, :unknown) do
      :unknown ->
        available = System.find_executable("tesseract") != nil
        :persistent_term.put({__MODULE__, :ocr}, available)
        available

      available ->
        available
    end
  end

  @doc """
  Checks that the extension is supported and that the file content matches
  it, without parsing the file. Cheap enough to run before accepting an upload.
  """
  @spec validate(String.t(), String.t()) :: :ok | {:error, String.t()}
  def validate(path, extension) do
    ext = String.downcase(extension)

    with :ok <- validate_extension(ext) do
      validate_signature(path, ext)
    end
  end

  @doc """
  Parses the file at `path` into blocks.

  ## Options

    * `:max_text_length` - reject files whose text is longer than this many
      characters (default: `max_text_length/0`)

  """
  @spec parse(String.t(), String.t(), keyword()) :: {:ok, parsed()} | {:error, String.t()}
  def parse(path, extension, opts \\ []) when is_binary(path) and is_binary(extension) do
    ext = String.downcase(extension)
    max_length = Keyword.get(opts, :max_text_length, @max_text_length)

    with :ok <- validate(path, ext),
         {:ok, parsed} <- extract(path, ext, max_length),
         :ok <- validate_length(text_length(parsed), max_length) do
      parsed = %{parsed | blocks: Headings.infer(parsed.blocks)}

      if parsed.blocks == [] do
        {:error, empty_message(ext)}
      else
        {:ok, parsed}
      end
    end
  end

  @doc "Parses pasted text (Markdown headings are recognised) into blocks."
  @spec parse_text(String.t()) :: parsed()
  def parse_text(text) when is_binary(text) do
    %{blocks: text |> Markdown.blocks() |> Headings.infer(), page_count: nil, metadata: %{}}
  end

  @doc """
  Returns `:ok` if `text_or_length` is within `max_length` characters,
  otherwise an error message suitable for showing to the user.
  """
  @spec validate_length(String.t() | non_neg_integer(), pos_integer()) ::
          :ok | {:error, String.t()}
  def validate_length(text_or_length, max_length \\ @max_text_length)

  def validate_length(text, max_length) when is_binary(text),
    do: validate_length(String.length(text), max_length)

  def validate_length(length, max_length) when length > max_length do
    {:error,
     "Text is too large (limit: #{format_count(max_length)} characters). Try a smaller document."}
  end

  def validate_length(_length, _max_length), do: :ok

  @doc "Joins the text of all blocks, for callers that need plain text."
  @spec to_text(parsed()) :: String.t()
  def to_text(%{blocks: blocks}), do: Enum.map_join(blocks, "\n\n", & &1.text)

  # --- Extraction ---------------------------------------------------------------

  defp extract(path, ext, _max_length) when ext in [".txt", ".md"] do
    case File.read(path) do
      {:ok, text} -> {:ok, parse_text(text)}
      {:error, reason} -> {:error, "Could not read file: #{:file.format_error(reason)}"}
    end
  end

  defp extract(path, ext, max_length) do
    with {:ok, bytes} <- read(path),
         {:ok, bytes, comments_removed?} <- prepare(bytes, ext),
         {:ok, xhtml, tika_meta} <- tika(bytes, ext, max_length) do
      %{blocks: blocks, page_count: page_count} = Xhtml.blocks(xhtml)

      metadata =
        tika_meta
        |> summarize_metadata()
        |> maybe_put(:comments_removed, comments_removed?)

      {:ok, %{blocks: blocks, page_count: page_count, metadata: metadata}}
    end
  end

  defp read(path) do
    case File.read(path) do
      {:ok, bytes} -> {:ok, bytes}
      {:error, reason} -> {:error, "Could not read file: #{:file.format_error(reason)}"}
    end
  end

  defp prepare(bytes, ".docx"), do: Docx.strip_comments(bytes)
  defp prepare(bytes, _ext), do: {:ok, bytes, false}

  # The XHTML is longer than the text it carries, so allow it extra room and
  # check the text length after parsing. Hitting the limit means Tika cut the
  # output short, which would silently lose the end of the document.
  defp tika(bytes, ext, max_length) do
    limit = max_length * 3

    case ExtractousEx.extract_from_bytes(bytes, tika_options(ext, limit)) do
      {:ok, %{content: xhtml}} when byte_size(xhtml) >= limit ->
        validate_length(max_length + 1, max_length)

      {:ok, %{content: xhtml, metadata: meta}} ->
        {:ok, xhtml, meta}

      {:error, reason} ->
        Logger.warning("Extraction failed for #{ext}: #{inspect(reason)}")
        {:error, "Could not extract text from this #{ext} file. It may be damaged or protected."}
    end
  end

  defp tika_options(".pdf", limit) do
    base = [xml: true, max_length: limit]

    if ocr_available?() do
      base ++ [pdf: [ocr_strategy: "AUTO"], ocr: [language: "eng", timeout_seconds: 300]]
    else
      base ++ [pdf: [ocr_strategy: "NO_OCR"]]
    end
  end

  defp tika_options(_ext, limit), do: [xml: true, max_length: limit]

  defp summarize_metadata(meta) do
    %{
      author: first(meta, ["dc:creator", "meta:author", "Author"]),
      created: first(meta, ["dcterms:created", "meta:creation-date", "Creation-Date"]),
      source_title: first(meta, ["dc:title", "title"])
    }
    |> Enum.reject(fn {_k, v} -> v in [nil, ""] end)
    |> Map.new()
  end

  defp first(meta, keys) do
    Enum.find_value(keys, fn key ->
      case Map.get(meta, key) do
        [value | _] -> value
        value when is_binary(value) -> value
        _ -> nil
      end
    end)
  end

  defp maybe_put(map, _key, false), do: map
  defp maybe_put(map, key, true), do: Map.put(map, key, true)

  defp text_length(%{blocks: blocks}), do: Enum.reduce(blocks, 0, &(&2 + String.length(&1.text)))

  defp empty_message(".pdf") do
    if ocr_available?() do
      "This PDF contains no readable text, even after OCR."
    else
      "This PDF has no text layer (it looks scanned). Install Tesseract " <>
        "(`sudo apt install tesseract-ocr`) and restart the app to read it with OCR."
    end
  end

  defp empty_message(_ext), do: "File produced no extractable text."

  # --- Validation -----------------------------------------------------------------

  defp validate_extension(ext) when ext in @supported_extensions, do: :ok

  defp validate_extension(ext) do
    {:error,
     "Unsupported file type: #{ext}. Supported: #{Enum.join(@supported_extensions, ", ")}"}
  end

  defp validate_signature(path, ext) when ext in [".txt", ".md", ".html", ".htm"] do
    case File.read(path) do
      {:ok, content} ->
        if String.valid?(content),
          do: :ok,
          else: {:error, "File content is not valid UTF-8 text"}

      {:error, reason} ->
        {:error, "Could not read file: #{:file.format_error(reason)}"}
    end
  end

  defp validate_signature(path, ext) do
    expected = signature(ext)

    case File.open(path, [:read, :binary], &IO.binread(&1, byte_size(expected))) do
      {:ok, ^expected} ->
        :ok

      {:ok, _} ->
        {:error, "File content does not match the #{ext} format"}

      {:error, reason} ->
        {:error, "Could not read file: #{:file.format_error(reason)}"}
    end
  end

  defp signature(".pdf"), do: @pdf_magic
  defp signature(".doc"), do: @ole2_magic
  defp signature(".rtf"), do: @rtf_magic
  # .docx, .pptx and .odt are zip packages
  defp signature(_zip_based), do: @zip_magic

  defp format_count(n) when n >= 1_000_000, do: "#{Float.round(n / 1_000_000, 1)}M"
  defp format_count(n) when n >= 1_000, do: "#{Float.round(n / 1_000, 1)}K"
  defp format_count(n), do: Integer.to_string(n)
end
