defmodule ExSemanticSearch.Storage do
  @moduledoc """
  Keeps the original file of every document, so results can link to it and
  documents can be re-indexed later.

  Files are content-addressed: stored under their SHA-256 hash, which also
  detects duplicate uploads. The root directory comes from
  `config :ex_semantic_search, ExSemanticSearch.Storage, root: ...`
  (`STORAGE_DIR` in `config/runtime.exs`).
  """

  @hash_chunk_bytes 1_048_576

  @type stored :: %{key: String.t(), sha256: String.t(), byte_size: non_neg_integer()}

  @doc "The storage root directory."
  @spec root() :: String.t()
  def root do
    Application.get_env(:ex_semantic_search, __MODULE__, [])
    |> Keyword.get(:root, default_root())
    |> Path.expand()
  end

  defp default_root, do: :filename.basedir(:user_data, "ex_semantic_search") |> Path.join("files")

  @doc "SHA-256 of a file, hex-encoded, read in chunks so large files are cheap."
  @spec sha256_file(String.t()) :: String.t()
  def sha256_file(path) do
    path
    |> File.stream!(@hash_chunk_bytes)
    |> Enum.reduce(:crypto.hash_init(:sha256), &:crypto.hash_update(&2, &1))
    |> :crypto.hash_final()
    |> Base.encode16(case: :lower)
  end

  @doc "SHA-256 of a binary, hex-encoded."
  @spec sha256(binary()) :: String.t()
  def sha256(binary), do: :crypto.hash(:sha256, binary) |> Base.encode16(case: :lower)

  @doc "Copies the file at `source` into storage."
  @spec put_file(String.t(), String.t()) :: {:ok, stored()} | {:error, String.t()}
  def put_file(source, extension) do
    sha = sha256_file(source)
    key = key(sha, extension)
    dest = path(key)

    with :ok <- File.mkdir_p(Path.dirname(dest)),
         :ok <- copy(source, dest) do
      {:ok, %{key: key, sha256: sha, byte_size: File.stat!(dest).size}}
    else
      {:error, reason} -> {:error, "Could not store file: #{format(reason)}"}
    end
  end

  @doc "Writes `binary` into storage."
  @spec put_binary(binary(), String.t()) :: {:ok, stored()} | {:error, String.t()}
  def put_binary(binary, extension) do
    sha = sha256(binary)
    key = key(sha, extension)
    dest = path(key)

    with :ok <- File.mkdir_p(Path.dirname(dest)),
         :ok <- File.write(dest, binary) do
      {:ok, %{key: key, sha256: sha, byte_size: byte_size(binary)}}
    else
      {:error, reason} -> {:error, "Could not store file: #{format(reason)}"}
    end
  end

  @doc "Absolute path of a stored file."
  @spec path(String.t()) :: String.t()
  def path(key) do
    # Keys are generated here, but never let one escape the root
    if String.contains?(key, ["..", "\0"]) or Path.type(key) != :relative do
      raise ArgumentError, "invalid storage key: #{inspect(key)}"
    end

    Path.join(root(), key)
  end

  @doc "Whether the stored file exists."
  @spec exists?(String.t() | nil) :: boolean()
  def exists?(nil), do: false
  def exists?(key), do: File.regular?(path(key))

  @doc "Deletes a stored file. Missing files are not an error."
  @spec delete(String.t() | nil) :: :ok
  def delete(nil), do: :ok

  def delete(key) do
    _ = File.rm(path(key))
    :ok
  end

  # "ab/abcdef….pdf": two-level fan-out keeps directories small
  defp key(sha, extension) do
    Path.join(String.slice(sha, 0, 2), sha <> String.downcase(extension))
  end

  # An identical file is already stored: nothing to do
  defp copy(source, dest) do
    if File.regular?(dest), do: :ok, else: File.cp(source, dest)
  end

  defp format(reason) when is_atom(reason), do: :file.format_error(reason) |> to_string()
  defp format(reason), do: inspect(reason)
end
