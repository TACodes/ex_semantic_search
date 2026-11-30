defmodule ExSemanticSearch.OcrTest do
  # Not async: one test switches OCR off globally
  use ExUnit.Case, async: false

  alias ExSemanticSearch.FileParser

  @moduletag :ocr
  @moduletag :test_documents
  @scanned Path.join([__DIR__, "..", "data", "eval", "scanned-contract-page.pdf"])
           |> Path.expand()

  test "reads a scanned PDF (no text layer) with OCR" do
    assert {:ok, parsed} = FileParser.parse(@scanned, ".pdf")

    assert parsed.page_count == 1
    assert FileParser.to_text(parsed) =~ "MASTER SUPPLY AGREEMENT"
    assert Enum.all?(parsed.blocks, &(&1.page == 1))
  end

  test "explains how to enable OCR when Tesseract is missing" do
    key = {FileParser, :ocr}
    :persistent_term.put(key, false)
    on_exit(fn -> :persistent_term.erase(key) end)

    assert {:error, message} = FileParser.parse(@scanned, ".pdf")
    assert message =~ "no text layer"
    assert message =~ "sudo apt install tesseract-ocr"
  end
end
