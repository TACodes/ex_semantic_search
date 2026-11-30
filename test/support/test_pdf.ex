defmodule ExSemanticSearch.TestPDF do
  @moduledoc """
  Builds small text PDFs for tests: one page per string, set in Helvetica.

  Lets tests exercise PDF pages, page links and file serving without bundling
  third-party documents (see `test/data/SOURCES.md`).
  """

  @line_chars 85

  @doc "Returns the bytes of a PDF with one page per string (ASCII text)."
  @spec build([String.t()]) :: binary()
  def build(pages) when is_list(pages) and pages != [] do
    count = length(pages)
    page_ids = Enum.map(0..(count - 1), &(4 + 2 * &1))

    objects =
      [
        "<< /Type /Catalog /Pages 2 0 R >>",
        "<< /Type /Pages /Kids [#{Enum.map_join(page_ids, " ", &"#{&1} 0 R")}] /Count #{count} >>",
        "<< /Type /Font /Subtype /Type1 /BaseFont /Helvetica >>"
      ] ++
        Enum.flat_map(Enum.zip(pages, page_ids), fn {text, page_id} ->
          stream = content(text)

          [
            "<< /Type /Page /Parent 2 0 R /MediaBox [0 0 612 792] " <>
              "/Resources << /Font << /F1 3 0 R >> >> /Contents #{page_id + 1} 0 R >>",
            "<< /Length #{byte_size(stream)} >>\nstream\n#{stream}\nendstream"
          ]
        end)

    {body, offsets} =
      objects
      |> Enum.with_index(1)
      |> Enum.reduce({"%PDF-1.4\n", []}, fn {object, id}, {body, offsets} ->
        {body <> "#{id} 0 obj\n#{object}\nendobj\n", [byte_size(body) | offsets]}
      end)

    xref =
      offsets
      |> Enum.reverse()
      |> Enum.map_join(&(String.pad_leading("#{&1}", 10, "0") <> " 00000 n \n"))

    size = length(objects) + 1

    body <>
      "xref\n0 #{size}\n0000000000 65535 f \n" <>
      xref <>
      "trailer\n<< /Size #{size} /Root 1 0 R >>\nstartxref\n#{byte_size(body)}\n%%EOF\n"
  end

  @doc "Writes a PDF to a temporary file and returns its path."
  @spec write!([String.t()]) :: String.t()
  def write!(pages) do
    path = Path.join(System.tmp_dir!(), "test-#{System.unique_integer([:positive])}.pdf")
    File.write!(path, build(pages))
    path
  end

  # Paragraphs separated by blank lines, wrapped to the page width
  defp content(text) do
    text
    |> String.split(~r/\n\s*\n/, trim: true)
    |> Enum.flat_map(&(wrap(&1) ++ [""]))
    |> Enum.with_index()
    |> Enum.map_join("\n", fn {line, i} ->
      "BT /F1 11 Tf 72 #{740 - i * 14} Td (#{escape(line)}) Tj ET"
    end)
  end

  defp wrap(paragraph) do
    paragraph
    |> String.split()
    |> Enum.reduce([""], fn word, [line | rest] ->
      cond do
        line == "" ->
          [word | rest]

        String.length(line) + 1 + String.length(word) <= @line_chars ->
          [line <> " " <> word | rest]

        true ->
          [word, line | rest]
      end
    end)
    |> Enum.reverse()
  end

  defp escape(line) do
    line
    |> String.replace("\\", "\\\\")
    |> String.replace("(", "\\(")
    |> String.replace(")", "\\)")
  end
end
