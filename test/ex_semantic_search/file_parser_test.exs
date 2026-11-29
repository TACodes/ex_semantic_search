defmodule ExSemanticSearch.FileParserTest do
  use ExUnit.Case, async: true

  alias ExSemanticSearch.FileParser

  @test_data_dir Path.join([__DIR__, "..", "data"]) |> Path.expand()

  describe "parse/2 with PDF files" do
    test "extracts text from Google 10-K PDF" do
      path = Path.join(@test_data_dir, "goog-10-k.pdf")
      assert {:ok, text} = FileParser.parse(path, ".pdf")
      assert is_binary(text)
      assert String.length(text) > 1000
    end

    test "extracts text from Meta 10-K PDF" do
      path = Path.join(@test_data_dir, "meta-10-k.pdf")
      assert {:ok, text} = FileParser.parse(path, ".pdf")
      assert is_binary(text)
      assert String.length(text) > 1000
    end

    test "returns error for non-existent PDF" do
      assert {:error, msg} = FileParser.parse("/tmp/nonexistent_file.pdf", ".pdf")
      assert msg =~ "Could not read file"
    end
  end

  describe "parse/2 with text and markdown files" do
    test "reads Google 10-K markdown file" do
      path = Path.join(@test_data_dir, "goog-10-k.md")
      assert {:ok, text} = FileParser.parse(path, ".md")
      assert is_binary(text)
      assert String.length(text) > 1000
    end

    test "reads Meta 10-K markdown file" do
      path = Path.join(@test_data_dir, "meta-10-k.md")
      assert {:ok, text} = FileParser.parse(path, ".md")
      assert is_binary(text)
      assert String.length(text) > 1000
    end

    test "handles .txt extension" do
      path = Path.join(@test_data_dir, "goog-10-k.md")
      assert {:ok, text} = FileParser.parse(path, ".txt")
      assert is_binary(text)
    end

    test "returns error for non-existent text file" do
      assert {:error, msg} = FileParser.parse("/tmp/nonexistent_file.txt", ".txt")
      assert msg =~ "Could not read file"
    end
  end

  describe "parse/2 with unsupported extensions" do
    test "returns error for unsupported file types" do
      assert {:error, msg} = FileParser.parse("/tmp/file.docx", ".docx")
      assert msg =~ "Unsupported file type"
    end
  end

  describe "supported_extensions/0" do
    test "lists the accepted upload extensions" do
      assert FileParser.supported_extensions() == ~w(.pdf .txt .md)
    end
  end

  describe "parse/2 PDF validation" do
    @tag :tmp_dir
    test "rejects a .pdf whose content is not a PDF", %{tmp_dir: tmp_dir} do
      path = Path.join(tmp_dir, "fake.pdf")
      File.write!(path, "just some text")

      assert {:error, msg} = FileParser.parse(path, ".pdf")
      assert msg =~ "invalid magic bytes"
    end

    @tag :tmp_dir
    test "rejects an empty .pdf", %{tmp_dir: tmp_dir} do
      path = Path.join(tmp_dir, "empty.pdf")
      File.write!(path, "")

      assert {:error, msg} = FileParser.parse(path, ".pdf")
      assert msg =~ "invalid magic bytes"
    end
  end

  describe "parse/3 length limit" do
    test "rejects text over the limit instead of silently truncating it" do
      path = Path.join(@test_data_dir, "small-test.txt")

      assert {:error, msg} = FileParser.parse(path, ".txt", max_text_length: 100)
      assert msg =~ "Text is too large (limit: 100 characters)"
    end

    test "extracts large PDFs past ExtractousEx's 500k-character default" do
      path = Path.join(@test_data_dir, "meta-10-k.pdf")

      assert {:ok, text} = FileParser.parse(path, ".pdf")
      assert String.length(text) > 500_000
    end
  end

  describe "extension/1" do
    test "extracts extension from filename" do
      assert FileParser.extension("document.pdf") == ".pdf"
      assert FileParser.extension("notes.txt") == ".txt"
      assert FileParser.extension("readme.md") == ".md"
      assert FileParser.extension("no-extension") == ""
    end
  end
end
