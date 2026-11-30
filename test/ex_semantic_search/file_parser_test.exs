defmodule ExSemanticSearch.FileParserTest do
  use ExUnit.Case, async: true

  alias ExSemanticSearch.{FileParser, TestPDF}
  alias ExSemanticSearch.FileParser.{Docx, Headings, Xhtml}

  @data Path.join([__DIR__, "..", "data"]) |> Path.expand()
  @eval Path.join(@data, "eval")

  defp text(parsed), do: FileParser.to_text(parsed)
  defp headings(parsed), do: for(%{type: :heading} = b <- parsed.blocks, do: b.text)

  describe "PDF" do
    defp parse_pdf(pages) do
      path = TestPDF.write!(pages)
      on_exit(fn -> File.rm(path) end)
      FileParser.parse(path, ".pdf")
    end

    test "puts each block on the page it appears on" do
      assert {:ok, parsed} =
               parse_pdf([
                 "Supply Agreement\n\nThis agreement starts on the effective date.",
                 "Insurance\n\nThe supplier maintains liability insurance.",
                 "Notices\n\nNotices must be in writing."
               ])

      assert parsed.page_count == 3

      page_of = fn prefix ->
        Enum.find(parsed.blocks, &String.starts_with?(&1.text, prefix)).page
      end

      assert page_of.("This agreement starts") == 1
      assert page_of.("The supplier maintains") == 2
      assert page_of.("Notices must be") == 3
    end

    test "removes text repeated in the margins of most pages" do
      topics = [
        "payment terms",
        "delivery dates",
        "warranty claims",
        "insurance cover",
        "governing law"
      ]

      pages =
        for {topic, n} <- Enum.with_index(topics, 1) do
          "ACME CONFIDENTIAL\n\nThis part of the agreement sets out the #{topic} agreed by the parties.\n\n#{n}"
        end

      assert {:ok, parsed} = parse_pdf(pages)

      refute Enum.any?(parsed.blocks, &(&1.text == "ACME CONFIDENTIAL"))
      refute Enum.any?(parsed.blocks, &(&1.text in ~w(1 2 3 4 5)))
      assert text(parsed) =~ "sets out the insurance cover agreed by the parties"
    end

    @tag :test_documents
    test "leaves out the bookmark outline that Tika appends after the last page" do
      assert {:ok, parsed} = FileParser.parse(Path.join(@eval, "nist-sp-800-63b.pdf"), ".pdf")

      last_page =
        for %{page: page, text: text} <- parsed.blocks, page == parsed.page_count, do: text

      refute "4.1.1 Permitted Authenticator Types" in last_page
      assert "4.1.1 Permitted Authenticator Types" in headings(parsed)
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
    @tag :test_documents
    test "keeps headings from heading styles" do
      assert {:ok, parsed} = FileParser.parse(Path.join(@eval, "rfc9700.docx"), ".docx")

      assert "Abstract" in headings(parsed)
      assert text(parsed) =~ "MUST NOT be used"
      # The converted RFC carries review comments
      assert parsed.metadata[:comments_removed]
    end

    test "reads documents with review comments (dropping the comments)" do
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
    @tag :test_documents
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
      path = Path.join(System.tmp_dir!(), "doc-#{System.unique_integer([:positive])}.md")
      body = String.duplicate("Revenue grew in every region during the year. ", 30)
      File.write!(path, "# Annual Report\n\n## Results\n\n#{body}\n\n## Outlook\n\n#{body}\n")
      on_exit(fn -> File.rm(path) end)

      assert {:ok, parsed} = FileParser.parse(path, ".md")
      assert headings(parsed) == ["Annual Report", "Results", "Outlook"]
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

    defp heading_texts(blocks), do: for(%{type: :heading, text: text} <- blocks, do: text)

    # A section's text: long enough to count as content of its own
    @body "The parties agree to the terms set out in this section, which apply from the start date."
    defp sections(titles), do: Enum.flat_map(titles, &[t(&1), t(@body)])

    test "recognises numbered and labelled section titles" do
      blocks =
        Headings.infer(
          sections([
            "Item 1A. Risk Factors",
            "Section 2. Payment Terms",
            "ARTICLE III Delivery",
            "6 Term and Termination.",
            "6.1 Initial Term",
            "ARTICLE XII Governing Law; Dispute Resolution"
          ])
        )

      assert for(%{type: :heading, level: level} <- blocks, do: level) == [2, 2, 2, 2, 3, 2]
    end

    test "a parent heading may be followed directly by its first sub-section" do
      blocks =
        Headings.infer([t("4 Setup"), t("4.1 Data"), t(@body), t("4.2 Training"), t(@body)])

      assert heading_texts(blocks) == ["4 Setup", "4.1 Data", "4.2 Training"]
    end

    test "keeps lines whose numbers break the document's order as text" do
      blocks =
        Headings.infer(
          sections(["1 Introduction", "40 Quarterly", "2 Methods", "3 Results", "4 Discussion"])
        )

      assert heading_texts(blocks) == ["1 Introduction", "2 Methods", "3 Results", "4 Discussion"]
    end

    test "numbering may start again, as in an exhibit attached to a contract" do
      blocks =
        Headings.infer(
          sections(["1 Definitions", "2 Supply", "3 Payment", "Exhibit A Pricing"]) ++
            sections(["1 Prices", "2 Adjustments"])
        )

      assert heading_texts(blocks) ==
               [
                 "1 Definitions",
                 "2 Supply",
                 "3 Payment",
                 "Exhibit A Pricing",
                 "1 Prices",
                 "2 Adjustments"
               ]
    end

    test "recognises lettered appendices and their sub-sections after the numbered ones" do
      blocks =
        Headings.infer(
          sections(["1 Scope", "2 Requirements", "Appendix A— Strength of Secrets"]) ++
            sections(["A.1 Introduction", "A.2 Length", "Exhibit B: Pricing"])
        )

      assert for(%{type: :heading} = b <- blocks, do: {b.text, b.level}) == [
               {"1 Scope", 2},
               {"2 Requirements", 2},
               {"Appendix A— Strength of Secrets", 2},
               {"A.1 Introduction", 3},
               {"A.2 Length", 3},
               {"Exhibit B: Pricing", 2}
             ]
    end

    test "splits a run-in heading off the paragraph it starts" do
      blocks =
        Headings.infer(
          sections(["1 Scope", "2 Terms"]) ++
            [
              t(
                "3 Payment. The buyer pays each invoice within forty-five days of receipt, by bank transfer."
              ),
              t(
                "16 U.S. Government Regulations. During the performance of this contract the supplier complies with all applicable rules."
              )
            ] ++ sections(["17 Notices"])
        )

      assert heading_texts(blocks) ==
               ["1 Scope", "2 Terms", "3 Payment", "16 U.S. Government Regulations", "17 Notices"]

      assert Enum.any?(
               blocks,
               &(&1.type == :text and String.starts_with?(&1.text, "The buyer pays"))
             )
    end

    test "a numbered sentence is not a run-in heading" do
      blocks =
        Headings.infer(
          sections(["1 Scope", "2 Terms", "3 Delivery"]) ++
            [
              t(
                "4. Supplier shall deliver the goods. Delivery is made to the address the buyer names."
              )
            ]
        )

      assert heading_texts(blocks) == ["1 Scope", "2 Terms", "3 Delivery"]
    end

    test "a bare letter is not a section number without a word such as Appendix" do
      blocks = Headings.infer(sections(["1 Scope", "2 Terms", "3 Fees", "B Pricing"]))
      assert heading_texts(blocks) == ["1 Scope", "2 Terms", "3 Fees"]
    end

    test "infers no headings when the numbering has no clear order" do
      # Chart labels in a report: numbers, but no section structure
      blocks =
        Headings.infer(
          sections([
            "40 Quarterly",
            "40 Annual",
            "100 Q1",
            "3 Leverage in the Financial Sector",
            "30 Percent",
            "1 Asset Valuations"
          ])
        )

      assert Enum.all?(blocks, &(&1.type == :text))
    end

    test "leaves a table of contents and sections without text of their own as text" do
      contents = [t("1 Introduction 3"), t("2 Methods 5"), t("3 Results 9")]

      body =
        sections(["1 Introduction", "2 Methods"]) ++
          [t("3 Results"), t("None.")] ++ sections(["4 Discussion"])

      assert heading_texts(Headings.infer(contents ++ body)) ==
               ["1 Introduction", "2 Methods", "4 Discussion"]
    end

    test "can be turned off" do
      Application.put_env(:ex_semantic_search, Headings, enabled: false)
      on_exit(fn -> Application.delete_env(:ex_semantic_search, Headings) end)

      blocks = Headings.infer(sections(["1 Introduction", "2 Methods", "3 Results"]))
      assert Enum.all?(blocks, &(&1.type == :text))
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

    @tag :test_documents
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
