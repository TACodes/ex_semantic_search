defmodule ExSemanticSearch.FileParser do
  @moduledoc """
  Extracts text content from uploaded files using ExtractousEx.
  Supports .pdf, .txt, and .md files. Validates file content against
  claimed extension using magic bytes.
  """

  @supported_extensions ~w(.pdf .txt .md)

  # PDF magic bytes: %PDF
  @pdf_magic "%PDF"

  @max_text_length Application.compile_env(
                     :ex_semantic_search,
                     [__MODULE__, :max_text_length],
                     5_000_000
                   )

  @doc "Returns the list of supported file extensions (lowercase, with leading dot)."
  @spec supported_extensions() :: [String.t()]
  def supported_extensions, do: @supported_extensions

  @doc "Returns the configured maximum length of extracted text, in characters."
  @spec max_text_length() :: pos_integer()
  def max_text_length, do: @max_text_length

  @doc """
  Parses a file at the given path and returns the extracted text.
  The file type is determined by the `extension` argument (e.g., ".pdf", ".txt", ".md").
  Validates that file content matches the claimed extension before extraction.

  ## Options

    * `:max_text_length` - reject files whose extracted text is longer than
      this many characters (default: `max_text_length/0`)

  """
  @spec parse(String.t(), String.t(), keyword()) :: {:ok, String.t()} | {:error, String.t()}
  def parse(path, extension, opts \\ []) when is_binary(path) and is_binary(extension) do
    ext = String.downcase(extension)
    max_length = Keyword.get(opts, :max_text_length, @max_text_length)

    with :ok <- validate_extension(ext),
         :ok <- validate_magic_bytes(path, ext),
         {:ok, content} <- extract(path, max_length),
         :ok <- validate_length(content, max_length) do
      case String.trim(content) do
        "" -> {:error, "File produced no extractable text"}
        text -> {:ok, text}
      end
    end
  end

  @doc """
  Returns `:ok` if `text` is within `max_length` characters, otherwise an error
  message suitable for showing to the user.
  """
  @spec validate_length(String.t(), pos_integer()) :: :ok | {:error, String.t()}
  def validate_length(text, max_length \\ @max_text_length) do
    if String.length(text) > max_length do
      {:error,
       "Text is too large (limit: #{format_count(max_length)} characters). " <>
         "Try a smaller document."}
    else
      :ok
    end
  end

  @doc """
  Derives a file extension from a filename string.
  """
  @spec extension(String.t()) :: String.t()
  def extension(filename) do
    Path.extname(filename)
  end

  defp validate_extension(ext) when ext in @supported_extensions, do: :ok
  defp validate_extension(ext), do: {:error, "Unsupported file type: #{ext}"}

  # ExtractousEx silently truncates at its own :max_length (500k chars by
  # default), so ask for one more character than allowed to detect oversized text.
  defp extract(path, max_length) do
    case ExtractousEx.extract_from_file(path, max_length: max_length + 1) do
      {:ok, %{content: content}} -> {:ok, content}
      {:error, reason} -> {:error, "Extraction failed: #{inspect(reason)}"}
    end
  end

  # Only the header is needed, so avoid reading the whole (possibly large) PDF
  defp validate_magic_bytes(path, ".pdf") do
    case File.open(path, [:read, :binary], &IO.binread(&1, byte_size(@pdf_magic))) do
      {:ok, @pdf_magic} ->
        :ok

      {:ok, _} ->
        {:error, "File content does not match PDF format (invalid magic bytes)"}

      {:error, reason} ->
        {:error, "Could not read file: #{inspect(reason)}"}
    end
  end

  # .txt and .md files should be valid UTF-8 text
  defp validate_magic_bytes(path, ext) when ext in [".txt", ".md"] do
    case File.read(path) do
      {:ok, content} ->
        if String.valid?(content) do
          :ok
        else
          {:error, "File content is not valid UTF-8 text"}
        end

      {:error, reason} ->
        {:error, "Could not read file: #{inspect(reason)}"}
    end
  end

  defp format_count(n) when n >= 1_000_000, do: "#{Float.round(n / 1_000_000, 1)}M"
  defp format_count(n) when n >= 1_000, do: "#{Float.round(n / 1_000, 1)}K"
  defp format_count(n), do: Integer.to_string(n)
end
