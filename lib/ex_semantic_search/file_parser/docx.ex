defmodule ExSemanticSearch.FileParser.Docx do
  @moduledoc """
  Works around a defect in the Tika build bundled with ExtractousEx: it cannot
  load the schema for Word comments, so *any* .docx with comments fails with
  "TIKA-198: Illegal IOException from OOXMLParser".

  `strip_comments/1` rewrites the package without the comments parts, their
  relationships and content-type entries, and the comment markers in the
  document body. The document text itself is untouched; only reviewer
  comments are dropped.
  """

  @comment_part ~r{^word/comments[A-Za-z]*\.xml$}
  @comment_rel ~r{<Relationship\b[^>]*Target="comments[A-Za-z]*\.xml"[^>]*/>}
  @comment_override ~r{<Override\b[^>]*PartName="/word/comments[A-Za-z]*\.xml"[^>]*/>}
  @comment_markers ~r{<w:comment(?:RangeStart|RangeEnd|Reference)\b[^>]*/>}

  @doc """
  Returns `{:ok, docx_binary, comments_removed?}`, or `{:error, reason}` if the
  input is not a readable zip archive.
  """
  @spec strip_comments(binary()) :: {:ok, binary(), boolean()} | {:error, String.t()}
  def strip_comments(docx) when is_binary(docx) do
    case :zip.unzip(docx, [:memory]) do
      {:ok, entries} -> rebuild_without_comments(docx, entries)
      {:error, reason} -> {:error, "Could not read the document package: #{inspect(reason)}"}
    end
  end

  defp rebuild_without_comments(docx, entries) do
    if Enum.any?(entries, fn {name, _} -> comment_part?(name) end) do
      entries
      |> Enum.reject(fn {name, _} -> comment_part?(name) end)
      |> Enum.map(&clean_entry/1)
      |> zip()
    else
      {:ok, docx, false}
    end
  end

  defp comment_part?(name), do: Regex.match?(@comment_part, to_string(name))

  defp clean_entry({name, data}) do
    data =
      case to_string(name) do
        "word/_rels/document.xml.rels" -> String.replace(data, @comment_rel, "")
        "[Content_Types].xml" -> String.replace(data, @comment_override, "")
        "word/document.xml" -> String.replace(data, @comment_markers, "")
        _ -> data
      end

    {name, data}
  end

  defp zip(entries) do
    case :zip.create(~c"document.docx", entries, [:memory]) do
      {:ok, {_name, binary}} -> {:ok, binary, true}
      {:error, reason} -> {:error, "Could not rebuild the document package: #{inspect(reason)}"}
    end
  end
end
