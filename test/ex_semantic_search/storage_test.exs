defmodule ExSemanticSearch.StorageTest do
  use ExUnit.Case, async: true

  alias ExSemanticSearch.Storage

  test "stores a binary under its hash and reads it back" do
    content = "stored #{System.unique_integer()}"
    assert {:ok, %{key: key, sha256: sha, byte_size: size}} = Storage.put_binary(content, ".TXT")

    assert sha == Storage.sha256(content)
    assert key == Path.join(String.slice(sha, 0, 2), sha <> ".txt")
    assert size == byte_size(content)
    assert File.read!(Storage.path(key)) == content
    assert Storage.exists?(key)

    Storage.delete(key)
    refute Storage.exists?(key)
  end

  test "stores a file and hashes it in chunks" do
    source = Path.join(System.tmp_dir!(), "src-#{System.unique_integer([:positive])}.pdf")
    File.write!(source, :crypto.strong_rand_bytes(3_000_000))
    on_exit(fn -> File.rm(source) end)

    assert {:ok, %{key: key, sha256: sha}} = Storage.put_file(source, ".pdf")
    assert sha == Storage.sha256(File.read!(source))
    assert File.read!(Storage.path(key)) == File.read!(source)
    Storage.delete(key)
  end

  test "refuses keys that would escape the storage root" do
    assert_raise ArgumentError, fn -> Storage.path("../etc/passwd") end
    assert_raise ArgumentError, fn -> Storage.path("/etc/passwd") end
  end

  test "deleting a missing file is not an error" do
    assert :ok = Storage.delete("ab/missing.txt")
    assert :ok = Storage.delete(nil)
  end
end
