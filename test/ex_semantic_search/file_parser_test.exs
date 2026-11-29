defmodule ExSemanticSearch.FileParserTest do
  use ExUnit.Case, async: true

  alias ExSemanticSearch.FileParser
  alias ExSemanticSearch.FileParser.{Docx, Headings, Xhtml}

  @data Path.join([__DIR__, "..", "data"]) |> Path.expand()
  @eval Path.join(@data, "eval")

  defp text(parsed), do: FileParser.to_text(parsed)
  defp headings(parsed), do: for(%{type: :heading} = b <- parsed.blocks, do: b.text)

  describe "PDF" do
    test "extracts page-numbered blocks" do
      assert {:ok, parsed} = FileParser.parse(Path.join(@data, "meta-10-k.pdf"), ".pdf")

      assert parsed.page_count == 171
      assert Enum.all?(parsed.blocks, &(&1.page in 1..171))
      assert String.length(text(parsed)) > 500_000
    end

    test "puts text on the page it appears on" do
      assert {:ok, parsed} =
               FileParser.parse(Path.join(@eval, "cuad-master-supply-agreement.pdf"), ".pdf")

      [block] = Enum.filter(parsed.blocks, &String.contains?(&1.text, "MASTER SUPPLY AGREEMENT"))
      assert block.page == 1
    end

    test "removes text repeated in the margins of most pages" do
      assert {:ok, parsed} = FileParser.parse(Path.join(@eval, "nist-sp-800-63b.pdf"), ".pdf")

      refute Enum.any?(
               parsed.blocks,
               &String.starts_with?(&1.text, "This publication is available free of charge")
             )

      assert text(parsed) =~ "Memorized secrets SHALL be at least 8 characters in length"
    end

    test "rejects a .pdf whose content is not a PDF" do
      path = Path.join(System.tmp_dir!(), "fake-#{System.unique_integer([:positive])}.pdf")
      File.write!(path, "just some text")
      on_exit(fn -> File.rm(path) end)

      assert {:error, msg} = FileParser.parse(path, ".pdf")
      assert msg =~ "does not match the .pdf format"
    end

    test "returns an error for a missing file" do
      assert {:error, msg} = FileParser.parse("/tmp/nonexistent_file.pdf", ".pdf")
      assert msg =~ "Could not read file"
    end
  end

  describe "Word documents" do
    test "keeps headings from heading styles" do
      assert {:ok, parsed} = FileParser.parse(Path.join(@eval, "rfc9700.docx"), ".docx")

      assert "Abstract" in headings(parsed)
      assert text(parsed) =~ "MUST NOT be used"
    end

    test "reads documents with review comments (dropping the comments)" do
      assert {:ok, parsed} = FileParser.parse(Path.join(@eval, "rfc9700.docx"), ".docx")
      assert parsed.metadata[:comments_removed]

      path = Path.join(System.tmp_dir!(), "comment-#{System.unique_integer([:positive])}.docx")
      File.write!(path, docx_with_comment())
      on_exit(fn -> File.rm(path) end)

      assert {:ok, parsed} = FileParser.parse(path, ".docx")
      assert text(parsed) =~ "Either party may terminate with 30 days notice."
      refute text(parsed) =~ "Check notice period"
    end

    test "leaves documents without comments untouched" do
      bytes = docx_without_comment()
      assert {:ok, ^bytes, false} = Docx.strip_comments(bytes)
    end

    test "rejects a .docx that is not a zip package" do
      path = Path.join(System.tmp_dir!(), "fake-#{System.unique_integer([:positive])}.docx")
      File.write!(path, "plain text pretending")
      on_exit(fn -> File.rm(path) end)

      assert {:error, msg} = FileParser.parse(path, ".docx")
      assert msg =~ "does not match the .docx format"
    end
  end

  describe "HTML" do
    test "keeps article headings and folds paragraph numbers into their text" do
      assert {:ok, parsed} = FileParser.parse(Path.join(@eval, "gdpr-uk.html"), ".html")

      assert Enum.any?(headings(parsed), &String.starts_with?(&1, "Article 33"))
      refute "1." in headings(parsed)
      assert Enum.any?(parsed.blocks, &(&1.type == :text and String.starts_with?(&1.text, "1. ")))
      assert parsed.page_count == nil
    end

    test "makes one block per table row" do
      html =
        "<html><body><table><tr><td>Fee</td><td>100</td></tr><tr><td>Term</td><td>5 years</td></tr></table></body></html>"

      assert %{blocks: [%{text: "Fee | 100"}, %{text: "Term | 5 years"}]} = Xhtml.blocks(html)
    end

    test "treats unknown wrapper tags as containers" do
      html =
        "<html><body><main><p>First.</p><custom-box><p>Second.</p></custom-box></main></body></html>"

      assert %{blocks: [%{text: "First."}, %{text: "Second."}]} = Xhtml.blocks(html)
    end

    test "joins words hyphenated across line breaks" do
      assert Xhtml.clean("inter-\nnational trade\n\nand more") == "international trade and more"
    end
  end

  describe "text and Markdown" do
    test "recognises Markdown headings and paragraphs" do
      assert {:ok, parsed} = FileParser.parse(Path.join(@data, "goog-10-k.md"), ".md")
      assert headings(parsed) != []
      assert String.length(text(parsed)) > 1000
    end

    test "parse_text/1 splits headings and paragraphs" do
      assert %{blocks: blocks} =
               FileParser.parse_text("# Title\n\nFirst line\nwraps here.\n\nSecond.")

      assert [
               %{type: :heading, text: "Title", level: 1},
               %{type: :text, text: "First line wraps here."},
               %{type: :text, text: "Second."}
             ] = blocks
    end

    test "rejects text that is not UTF-8" do
      path = Path.join(System.tmp_dir!(), "latin1-#{System.unique_integer([:positive])}.txt")
      File.write!(path, <<0xFF, 0xFE, 0x41>>)
      on_exit(fn -> File.rm(path) end)

      assert {:error, msg} = FileParser.parse(path, ".txt")
      assert msg =~ "not valid UTF-8"
    end
  end

  describe "numbered headings in documents without heading markup" do
    defp t(text), do: %{type: :text, text: text, level: nil, page: 1}

    test "recognises numbered and labelled section titles" do
      blocks =
        Headings.infer([
          t("6 Term and Termination."),
          t("6.1 Initial Term"),
          t("Section 4. Payment Terms"),
          t("ARTICLE XII Governing Law; Dispute Resolution"),
          t("Item 1A. Risk Factors")
        ])

      assert Enum.map(blocks, &{&1.type, &1.level}) ==
               [heading: 2, heading: 3, heading: 2, heading: 2, heading: 2]
    end

    test "leaves sentences and numbered list items as text" do
      blocks =
        Headings.infer([
          t("1. Supplier shall deliver the goods on time."),
          t(
            "6.1 This Agreement will commence on the Effective Date and continue for five years."
          ),
          t("2022 2021 2020")
        ])

      assert Enum.all?(blocks, &(&1.type == :text))
    end

    test "doesn't touch documents that already have headings" do
      blocks = [
        %{type: :heading, text: "Terms", level: 1, page: nil},
        t("6 Term and Termination")
      ]

      assert Headings.infer(blocks) == blocks
    end

    test "splits a contract PDF into its numbered sections" do
      assert {:ok, parsed} =
               FileParser.parse(Path.join(@eval, "cuad-master-supply-agreement.pdf"), ".pdf")

      assert "6 Term and Termination." in headings(parsed)
    end
  end

  describe "limits and validation" do
    test "rejects unsupported file types" do
      assert {:error, msg} = FileParser.parse("/tmp/file.exe", ".exe")
      assert msg =~ "Unsupported file type: .exe"
    end

    test "rejects text over the limit instead of silently truncating it" do
      path = Path.join(@data, "small-test.txt")

      assert {:error, msg} = FileParser.parse(path, ".txt", max_text_length: 100)
      assert msg =~ "Text is too large (limit: 100 characters)"
    end

    test "lists the supported extensions" do
      assert FileParser.supported_extensions() ==
               ~w(.doc .docx .htm .html .md .odt .pdf .pptx .rtf .txt)
    end

    test "extension/1 lowercases" do
      assert FileParser.extension("Report.PDF") == ".pdf"
      assert FileParser.extension("no-extension") == ""
    end
  end

  # A minimal Word package with one reviewer comment, like Word produces
  @w ~s(xmlns:w="http://schemas.openxmlformats.org/wordprocessingml/2006/main")

  defp docx_with_comment do
    body =
      ~s(<w:p><w:commentRangeStart w:id="0"/><w:r><w:t>Either party may terminate with 30 days notice.</w:t></w:r>) <>
        ~s(<w:commentRangeEnd w:id="0"/><w:r><w:commentReference w:id="0"/></w:r></w:p>)

    docx(body, [
      {~c"word/comments.xml",
       ~s(<?xml version="1.0" encoding="UTF-8"?><w:comments #{@w}><w:comment w:id="0" w:author="Reviewer"><w:p><w:r><w:t>Check notice period with legal.</w:t></w:r></w:p></w:comment></w:comments>)}
    ])
  end

  defp docx_without_comment do
    docx(~s(<w:p><w:r><w:t>Plain paragraph.</w:t></w:r></w:p>), [])
  end

  defp docx(body, extra_parts) do
    comments? = extra_parts != []

    override =
      if comments?,
        do:
          ~s(<Override PartName="/word/comments.xml" ContentType="application/vnd.openxmlformats-officedocument.wordprocessingml.comments+xml"/>),
        else: ""

    rel =
      if comments?,
        do:
          ~s(<Relationship Id="rId9" Type="http://schemas.openxmlformats.org/officeDocument/2006/relationships/comments" Target="comments.xml"/>),
        else: ""

    files =
      [
        {~c"[Content_Types].xml",
         ~s(<?xml version="1.0" encoding="UTF-8"?><Types xmlns="http://schemas.openxmlformats.org/package/2006/content-types"><Default Extension="rels" ContentType="application/vnd.openxmlformats-package.relationships+xml"/><Default Extension="xml" ContentType="application/xml"/><Override PartName="/word/document.xml" ContentType="application/vnd.openxmlformats-officedocument.wordprocessingml.document.main+xml"/>#{override}</Types>)},
        {~c"_rels/.rels",
         ~s(<?xml version="1.0" encoding="UTF-8"?><Relationships xmlns="http://schemas.openxmlformats.org/package/2006/relationships"><Relationship Id="rId1" Type="http://schemas.openxmlformats.org/officeDocument/2006/relationships/officeDocument" Target="word/document.xml"/></Relationships>)},
        {~c"word/_rels/document.xml.rels",
         ~s(<?xml version="1.0" encoding="UTF-8"?><Relationships xmlns="http://schemas.openxmlformats.org/package/2006/relationships">#{rel}</Relationships>)},
        {~c"word/document.xml",
         ~s(<?xml version="1.0" encoding="UTF-8"?><w:document #{@w}><w:body>#{body}</w:body></w:document>)}
      ] ++ extra_parts

    {:ok, {_, binary}} = :zip.create(~c"test.docx", files, [:memory])
    binary
  end
end
