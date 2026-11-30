defmodule ExSemanticSearch.FileParser.Xhtml do
  @moduledoc """
  Converts the XHTML that Tika produces into text blocks.

  * `<div class="page">` (PDF) sets the page number of the blocks inside it.
    Text outside the pages (the PDF's bookmark outline) is dropped.
  * `<h1>`–`<h6>` become heading blocks.
  * Paragraph-like elements (`p`, `li`, `pre`, `blockquote`, …) become text
    blocks; each table row becomes one block with its cells joined by `|`.
  * For PDFs, lines repeated at the top or bottom of many pages (running
    headers, footers, page numbers) are removed, and words hyphenated across
    line breaks are joined.
  """

  @heading_levels %{"h1" => 1, "h2" => 2, "h3" => 3, "h4" => 4, "h5" => 5, "h6" => 6}
  @text_tags ~w(p li pre blockquote dt dd caption figcaption address)
  @skip_tags ~w(head script style title meta link noscript)
  # Everything that isn't inline is treated as a container whose children
  # are walked, so unknown structural tags never swallow a whole document
  @inline_tags ~w(a abbr b bdi bdo big cite code data del dfn em font i img ins kbd label
                  mark q s samp small span strike strong sub sup time tt u var wbr)

  # A short line must repeat on this share of pages to count as a running
  # header, footer or margin note
  @furniture_share 0.3
  @furniture_min_pages 4
  @furniture_max_length 120
  @page_number ~r/^\s*(page\s*)?\d+(\s*(of|\/)\s*\d+)?\s*$/iu
  # "1.", "(a)", "F22." — numbering that some HTML marks up as a heading
  @numbering_only ~r/^[\W_]*[A-Za-z]{0,2}\d{0,4}[A-Za-z]?[.):]?[\W_]*$/u

  @doc "Returns `%{blocks: blocks, page_count: n | nil}` for an XHTML document."
  @spec blocks(String.t()) :: %{blocks: [map()], page_count: non_neg_integer() | nil}
  def blocks(xhtml) when is_binary(xhtml) do
    tree = xhtml |> LazyHTML.from_document() |> LazyHTML.to_tree()
    {acc, state} = walk(tree, %{page: nil, pages: 0}, [])
    blocks = acc |> Enum.reverse() |> fold_numbering_headings()

    if state.pages > 0 do
      # Text outside the pages isn't page content: for PDFs, Tika appends the
      # bookmark outline there (a list of section titles).
      blocks = Enum.reject(blocks, &is_nil(&1.page))
      %{blocks: remove_page_furniture(blocks, state.pages), page_count: state.pages}
    else
      %{blocks: blocks, page_count: nil}
    end
  end

  # --- Tree walk ------------------------------------------------------------------

  # Consecutive inline nodes (text, links, spans) at container level are
  # collected and emitted as one paragraph when a block element follows.
  defp walk(nodes, state, acc) do
    {acc, state, pending} =
      Enum.reduce(nodes, {acc, state, []}, fn node, {acc, state, pending} ->
        if inline?(node) do
          {acc, state, [node | pending]}
        else
          acc = flush_inline(pending, state, acc)
          {acc, state} = visit(node, state, acc)
          {acc, state, []}
        end
      end)

    {flush_inline(pending, state, acc), state}
  end

  defp visit({:comment, _}, state, acc), do: {acc, state}
  defp visit({tag, _attrs, _children}, state, acc) when tag in @skip_tags, do: {acc, state}

  defp visit({"div", attrs, children}, state, acc) do
    if page_div?(attrs) do
      page = state.pages + 1
      {acc, inner} = walk(children, %{state | page: page, pages: page}, acc)
      {acc, %{inner | page: nil}}
    else
      walk(children, state, acc)
    end
  end

  defp visit({tag, _attrs, children}, state, acc) when is_map_key(@heading_levels, tag) do
    {emit(acc, :heading, text_of(children), @heading_levels[tag], state.page), state}
  end

  defp visit({"table", _attrs, children}, state, acc) do
    rows =
      children
      |> rows()
      |> Enum.map(fn cells -> cells |> Enum.map(&text_of/1) |> Enum.reject(&(&1 == "")) end)
      |> Enum.reject(&(&1 == []))

    acc = Enum.reduce(rows, acc, &emit(&2, :text, Enum.join(&1, " | "), nil, state.page))
    {acc, state}
  end

  defp visit({tag, _attrs, children}, state, acc) when tag in @text_tags do
    if Enum.any?(children, &block_element?/1) do
      # e.g. <li> containing <p> or a nested list: emit each part on its own
      walk(children, state, acc)
    else
      {emit(acc, :text, text_of(children), nil, state.page), state}
    end
  end

  defp visit({_tag, _attrs, children}, state, acc), do: walk(children, state, acc)

  defp flush_inline([], _state, acc), do: acc

  defp flush_inline(pending, state, acc) do
    emit(acc, :text, pending |> Enum.reverse() |> text_of(), nil, state.page)
  end

  defp emit(acc, type, text, level, page) do
    case clean(text) do
      "" -> acc
      text -> [%{type: type, text: text, level: level, page: page} | acc]
    end
  end

  defp rows(nodes) do
    Enum.flat_map(nodes, fn
      {"tr", _, cells} -> [for({tag, _, c} <- cells, tag in ["td", "th"], do: c)]
      {tag, _, children} when tag in ["thead", "tbody", "tfoot"] -> rows(children)
      _ -> []
    end)
  end

  defp inline?(text) when is_binary(text), do: true
  defp inline?({:comment, _}), do: false
  defp inline?({tag, _, _}), do: tag in @inline_tags or tag == "br"

  defp block_element?({tag, _, _}), do: tag not in @inline_tags and tag not in ["br" | @skip_tags]
  defp block_element?(_), do: false

  defp page_div?(attrs) do
    Enum.any?(attrs, fn {name, value} -> name == "class" and value == "page" end)
  end

  defp text_of(nodes) when is_list(nodes), do: Enum.map_join(nodes, &text_of/1)
  defp text_of(text) when is_binary(text), do: text
  defp text_of({"br", _, _}), do: "\n"
  defp text_of({:comment, _}), do: ""
  defp text_of({tag, _, _}) when tag in @skip_tags, do: ""
  defp text_of({tag, _, children}) when tag in @inline_tags, do: text_of(children)
  defp text_of({_tag, _, children}), do: "\n" <> text_of(children) <> "\n"

  @doc false
  # Joins words hyphenated across line breaks, drops soft hyphens, control
  # characters and pilcrow anchors, and collapses whitespace.
  @spec clean(String.t()) :: String.t()
  def clean(text) do
    text
    |> String.replace(~r/(\p{Ll})-[ \t]*\n\s*(\p{Ll})/u, "\\1\\2")
    |> String.replace(~r/[\x{00AD}\x{00B6}]|[\x00-\x08\x0B\x0C\x0E-\x1F]/u, "")
    |> String.replace(~r/\s+/u, " ")
    |> String.trim()
  end

  # A "heading" that is only a number ("1.", "(a)") is a list label: it
  # becomes the start of the paragraph it numbers instead of replacing the
  # real section heading (e.g. "Article 33 …") in the heading path.
  defp fold_numbering_headings(blocks) do
    {acc, pending} =
      Enum.reduce(blocks, {[], nil}, fn block, {acc, pending} ->
        cond do
          block.type == :heading and Regex.match?(@numbering_only, block.text) ->
            {acc, join_label(pending, block.text)}

          pending != nil and block.type == :text ->
            {[%{block | text: pending <> " " <> block.text} | acc], nil}

          pending != nil ->
            {[block, %{block | type: :text, text: pending, level: nil} | acc], nil}

          true ->
            {[block | acc], nil}
        end
      end)

    acc = if pending, do: [%{type: :text, text: pending, level: nil, page: nil} | acc], else: acc
    Enum.reverse(acc)
  end

  defp join_label(nil, label), do: label
  defp join_label(pending, label), do: pending <> " " <> label

  # --- Running headers, footers and margin notes ---------------------------------

  defp remove_page_furniture(blocks, pages) when pages < @furniture_min_pages, do: blocks

  defp remove_page_furniture(blocks, pages) do
    threshold = max(3, ceil(pages * @furniture_share))

    repeated =
      blocks
      |> Enum.filter(&short?/1)
      |> Enum.uniq_by(&{&1.page, signature(&1.text)})
      |> Enum.frequencies_by(&signature(&1.text))
      |> Enum.filter(fn {_sig, count} -> count >= threshold end)
      |> MapSet.new(fn {sig, _} -> sig end)

    edges = edge_set(blocks)

    Enum.reject(blocks, fn block ->
      sig = signature(block.text)

      (short?(block) and MapSet.member?(repeated, sig)) or
        (Regex.match?(@page_number, block.text) and MapSet.member?(edges, {block.page, sig}))
    end)
  end

  defp short?(block), do: block.page != nil and String.length(block.text) <= @furniture_max_length

  # The first two and last two blocks of each page, where page numbers sit
  defp edge_set(blocks) do
    blocks
    |> Enum.filter(&(&1.page != nil))
    |> Enum.chunk_by(& &1.page)
    |> Enum.flat_map(fn page_blocks ->
      (Enum.take(page_blocks, 2) ++ Enum.take(page_blocks, -2))
      |> Enum.map(&{&1.page, signature(&1.text)})
    end)
    |> MapSet.new()
  end

  # Page numbers and dates differ from page to page; ignore digits
  defp signature(text) do
    text |> String.downcase() |> String.replace(~r/\d+/u, "#") |> String.replace(~r/\s+/u, " ")
  end
end
