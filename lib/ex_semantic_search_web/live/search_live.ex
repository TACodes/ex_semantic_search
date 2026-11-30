defmodule ExSemanticSearchWeb.SearchLive do
  @moduledoc """
  Search page. The query and filters live in the URL (`/?q=…&docs=1,2&tag=…`),
  so searches can be bookmarked and the back button works.
  """

  use ExSemanticSearchWeb, :live_view

  alias ExSemanticSearch.{Search, Store}

  @max_query_length 1_000
  @page_size 10
  @max_results 30

  @impl true
  def mount(_params, _session, socket) do
    if connected?(socket), do: Store.subscribe()

    {:ok,
     socket
     |> assign(:page_title, "Search")
     |> assign(query: "", filters: %{docs: [], tag: nil})
     |> assign(results: [], highlights: %{}, visible: @page_size, context: %{})
     |> assign(searching: false, searched: nil, ms: nil, reranked: false)
     |> assign_library()}
  end

  @impl true
  def handle_params(params, _uri, socket) do
    query = params |> Map.get("q", "") |> String.trim()
    filters = %{docs: parse_ids(params["docs"]), tag: blank_to_nil(params["tag"])}
    socket = assign(socket, query: query, filters: filters, form: search_form(query))

    cond do
      query == "" ->
        {:noreply, assign(socket, results: [], searched: nil, searching: false)}

      String.length(query) > @max_query_length ->
        {:noreply,
         put_flash(socket, :error, "Query is too long (max #{@max_query_length} characters).")}

      String.match?(query, ~r/^[\p{P}\p{S}\s]+$/u) ->
        {:noreply, put_flash(socket, :error, "Please enter a meaningful search query.")}

      true ->
        # Cancel any in-flight search; start_async also ignores a stale result
        {:noreply,
         socket
         |> assign(searching: true, results: [], context: %{}, visible: @page_size)
         |> cancel_async(:search)
         |> start_async(:search, fn -> run_search(query, filters) end)}
    end
  end

  @impl true
  def handle_event("search", %{"search" => params}, socket) do
    {:noreply, push_patch(socket, to: search_path(params["query"], filters_from(params)))}
  end

  # Filters apply immediately; typing in the query box doesn't search until submit
  def handle_event("filter", %{"search" => params}, socket) do
    filters = filters_from(params)

    if filters == socket.assigns.filters do
      {:noreply, socket}
    else
      {:noreply, push_patch(socket, to: search_path(socket.assigns.query, filters))}
    end
  end

  def handle_event("clear_filters", _params, socket) do
    {:noreply, push_patch(socket, to: search_path(socket.assigns.query, %{docs: [], tag: nil}))}
  end

  def handle_event("more", _params, socket) do
    {:noreply, update(socket, :visible, &min(&1 + @page_size, length(socket.assigns.results)))}
  end

  def handle_event("context", %{"id" => id}, socket) do
    with {id, ""} <- Integer.parse(id),
         %{} = result <- Enum.find(socket.assigns.results, &(&1.id == id)) do
      context =
        if Map.has_key?(socket.assigns.context, id),
          do: Map.delete(socket.assigns.context, id),
          else: Map.put(socket.assigns.context, id, Search.neighbors(result))

      {:noreply, assign(socket, :context, context)}
    else
      _ -> {:noreply, socket}
    end
  end

  @impl true
  def handle_async(:search, {:ok, {results, highlights, ms, reranked}}, socket) do
    {:noreply,
     assign(socket,
       results: results,
       highlights: highlights,
       ms: ms,
       reranked: reranked,
       searching: false,
       searched: socket.assigns.query
     )}
  end

  def handle_async(:search, {:exit, reason}, socket) do
    {:noreply,
     socket
     |> assign(searching: false)
     |> put_flash(:error, "Search failed: #{format_exit(reason)}")}
  end

  @impl true
  def handle_info({:ingest_progress, _id, _done, _total}, socket), do: {:noreply, socket}

  def handle_info({event, _}, socket) when event in [:document_changed, :document_deleted],
    do: {:noreply, assign_library(socket)}

  defp run_search(query, filters) do
    %{results: results, ms: ms, reranked: reranked} =
      Search.search(query,
        limit: @max_results,
        document_ids: filters.docs,
        tags: List.wrap(filters.tag)
      )

    {results, Search.highlight(results, query), ms, reranked}
  end

  defp assign_library(socket) do
    documents = Store.list_documents()

    assign(socket,
      documents: Enum.filter(documents, &(&1.chunk_count > 0)),
      library_size: length(documents),
      pending: Enum.count(documents, &(&1.status in ~w(queued processing needs_reindex))),
      tags: Store.list_tags()
    )
  end

  # --- Rendering ------------------------------------------------------------------

  @impl true
  def render(assigns) do
    ~H"""
    <Layouts.app flash={@flash} active={:search}>
      <section class="space-y-4">
        <h1 class="text-2xl font-bold">Search your documents</h1>

        <div :if={@library_size == 0} class="alert alert-info" id="empty-library">
          <.icon name="hero-information-circle" class="size-5" />
          <span>
            Your library is empty.
            <.link navigate={~p"/documents"} class="link font-semibold">Add documents</.link>
            to start searching.
          </span>
        </div>

        <.form
          for={@form}
          id="search-form"
          phx-submit="search"
          phx-change="filter"
          class="space-y-3"
        >
          <div class="flex gap-3 items-end">
            <div class="flex-1">
              <.input
                field={@form[:query]}
                type="search"
                placeholder="Ask a question or describe what you're looking for…"
                aria-label="Search query"
                autofocus
              />
            </div>
            <button type="submit" class="btn btn-primary h-10 px-6" disabled={@searching}>
              {if @searching, do: "Searching…", else: "Search"}
            </button>
          </div>

          <div class="flex flex-wrap items-center gap-2 text-sm" id="search-filters">
            <details class="dropdown" id="document-filter">
              <summary class="btn btn-sm btn-outline">
                <.icon name="hero-document-text" class="size-4" />
                {documents_label(@filters.docs)}
              </summary>
              <div class="dropdown-content z-10 mt-1 w-80 max-h-80 overflow-y-auto rounded-box border border-base-300 bg-base-100 p-2 shadow">
                <p :if={@documents == []} class="p-2 text-base-content/60">No documents yet.</p>
                <label
                  :for={doc <- @documents}
                  class="flex cursor-pointer items-start gap-2 rounded p-2 hover:bg-base-200"
                >
                  <input
                    type="checkbox"
                    name="search[docs][]"
                    value={doc.id}
                    checked={doc.id in @filters.docs}
                    class="checkbox checkbox-sm mt-0.5"
                  />
                  <span class="leading-tight">{doc.title}</span>
                </label>
              </div>
            </details>

            <select
              :if={@tags != []}
              name="search[tag]"
              class="select select-sm select-bordered w-auto"
              aria-label="Filter by tag"
            >
              <option value="">All tags</option>
              <option :for={tag <- @tags} value={tag} selected={tag == @filters.tag}>{tag}</option>
            </select>

            <button
              :if={@filters.docs != [] or @filters.tag}
              type="button"
              phx-click="clear_filters"
              class="btn btn-sm btn-ghost"
            >
              Clear filters
            </button>
          </div>
        </.form>

        <p :if={@pending > 0} class="text-sm text-base-content/60" id="pending-notice">
          <.icon name="hero-arrow-path" class="size-4 animate-spin" />
          {@pending} {if @pending == 1, do: "document is", else: "documents are"} still being indexed
          and may not appear in results yet.
        </p>
      </section>

      <section id="search-results" class="space-y-4" aria-live="polite">
        <p :if={@searching} class="text-base-content/60 animate-pulse">Searching…</p>

        <div :if={not @searching and @searched}>
          <p class="text-sm text-base-content/60" id="result-summary">
            {result_summary(@results, @ms)}
          </p>

          <div
            :if={@reranked and @results != [] and hd(@results).relevance != :strong}
            class={[
              "alert mt-3",
              if(hd(@results).relevance == :weak, do: "alert-warning", else: "alert-info alert-soft")
            ]}
            id="no-strong-match"
          >
            <.icon
              name={
                if hd(@results).relevance == :weak,
                  do: "hero-exclamation-triangle",
                  else: "hero-information-circle"
              }
              class="size-5"
            />
            <span>
              <span :if={hd(@results).relevance == :weak}>
                No strong match. These are the closest passages, but they may not answer your question.
              </span>
              <span :if={hd(@results).relevance != :weak}>
                No strong match. Check whether these passages answer your question.
              </span>
              If you know the term the document itself uses (say "renewal" rather than "roll over"),
              try searching with it.
            </span>
          </div>

          <p :if={@results == []} class="mt-3 text-base-content/60">
            No matching passages found for "{@searched}".
          </p>
        </div>

        <.result
          :for={{result, rank} <- @results |> Enum.take(@visible) |> Enum.with_index(1)}
          result={result}
          rank={rank}
          segments={@highlights[result.id]}
          context={@context[result.id]}
        />

        <div :if={not @searching and @visible < length(@results)} class="text-center">
          <button phx-click="more" class="btn btn-outline" id="load-more">
            Show more results ({length(@results) - @visible} more)
          </button>
        </div>
      </section>
    </Layouts.app>
    """
  end

  attr :result, :map, required: true
  attr :rank, :integer, required: true
  attr :segments, :list, default: nil
  attr :context, :list, default: nil

  defp result(assigns) do
    ~H"""
    <article id={"result-#{@result.id}"} class="card border border-base-300 bg-base-100 p-4">
      <header class="flex flex-wrap items-baseline gap-x-3 gap-y-1 text-sm">
        <span class="text-base-content/50">#{@rank}</span>
        <span class="font-semibold">{@result.document_title}</span>
        <span :if={pages(@result)} class="text-base-content/70">{pages(@result)}</span>
        <span
          :if={@result.heading}
          class="min-w-0 truncate text-base-content/60"
          title={@result.heading}
        >
          § {@result.heading}
        </span>
        <span class="ml-auto"><.relevance_badge relevance={@result.relevance} /></span>
      </header>

      <p class="mt-2 text-sm leading-relaxed">
        {highlighted(@segments || [{:text, @result.chunk_text}])}
      </p>

      <div
        :if={@context}
        class="mt-3 space-y-2 border-l-2 border-base-300 pl-3 text-sm text-base-content/70"
      >
        <p :if={@context == []}>This is the only passage in the document.</p>
        <div :for={chunk <- @context}>
          <p class="text-xs font-semibold uppercase">
            {if chunk.chunk_index < @result.chunk_index, do: "Before", else: "After"}
          </p>
          <p>{highlighted([{:text, chunk.chunk_text}])}</p>
        </div>
      </div>

      <footer class="mt-3 flex flex-wrap gap-2">
        <a
          :if={@result.document_filename}
          href={file_url(@result)}
          target="_blank"
          rel="noopener"
          class="btn btn-xs btn-ghost"
        >
          <.icon name="hero-arrow-top-right-on-square" class="size-4" />
          {open_label(@result)}
        </a>
        <button
          type="button"
          phx-click="context"
          phx-value-id={@result.id}
          class="btn btn-xs btn-ghost"
        >
          <.icon name="hero-bars-3-bottom-left" class="size-4" />
          {if @context, do: "Hide surrounding text", else: "Show surrounding text"}
        </button>
      </footer>
    </article>
    """
  end

  attr :relevance, :atom, default: nil

  defp relevance_badge(%{relevance: nil} = assigns), do: ~H""

  defp relevance_badge(assigns) do
    ~H"""
    <span class={["badge badge-sm font-semibold", badge_class(@relevance)]}>
      {relevance_label(@relevance)}
    </span>
    """
  end

  defp badge_class(:strong), do: "badge-success"
  defp badge_class(:possible), do: "badge-warning"
  defp badge_class(:weak), do: "badge-ghost"

  defp relevance_label(:strong), do: "Strong match"
  defp relevance_label(:possible), do: "Possible match"
  defp relevance_label(:weak), do: "Weak match"

  # --- Helpers --------------------------------------------------------------------

  # Every piece of document text is HTML-escaped here; only our own <mark>
  # and <br> tags are added. Line breaks become <br> so paragraph breaks
  # survive without whitespace-sensitive CSS.
  defp highlighted(segments) do
    segments
    |> Enum.map(fn
      {:mark, text} ->
        [
          ~s(<mark class="rounded bg-warning/40 px-0.5 text-base-content">),
          escape(text),
          "</mark>"
        ]

      {:text, text} ->
        escape(text)
    end)
    |> Phoenix.HTML.raw()
  end

  defp escape(text) do
    text
    |> Phoenix.HTML.html_escape()
    |> Phoenix.HTML.safe_to_string()
    |> String.replace("\n", "<br>")
  end

  defp search_form(query), do: to_form(%{"query" => query}, as: :search)

  defp filters_from(params) do
    %{docs: parse_ids(params["docs"]), tag: blank_to_nil(params["tag"])}
  end

  defp search_path(query, filters) do
    params =
      [
        {"q", String.trim(query || "")},
        {"docs", Enum.join(filters.docs, ",")},
        {"tag", filters.tag || ""}
      ]
      |> Enum.reject(fn {_k, v} -> v == "" end)

    ~p"/?#{params}"
  end

  defp parse_ids(nil), do: []
  defp parse_ids(ids) when is_list(ids), do: ids |> Enum.join(",") |> parse_ids()

  defp parse_ids(ids) when is_binary(ids) do
    ids
    |> String.split(",", trim: true)
    |> Enum.flat_map(fn id ->
      case Integer.parse(String.trim(id)) do
        {id, ""} -> [id]
        _ -> []
      end
    end)
    |> Enum.uniq()
    |> Enum.sort()
  end

  defp blank_to_nil(value) when value in [nil, ""], do: nil
  defp blank_to_nil(value), do: value

  defp documents_label([]), do: "All documents"
  defp documents_label([_]), do: "1 document"
  defp documents_label(ids), do: "#{length(ids)} documents"

  defp result_summary([], _ms), do: ""

  defp result_summary(results, ms) do
    count = length(results)
    "#{count} #{if count == 1, do: "result", else: "results"} · #{Float.round(ms / 1000, 2)} s"
  end

  defp pages(%{page_start: nil}), do: nil
  defp pages(%{page_start: p, page_end: p}), do: "p. #{p}"
  defp pages(%{page_start: first, page_end: last}), do: "pp. #{first}–#{last}"

  defp file_url(%{document_id: id, page_start: page, document_content_type: "application/pdf"})
       when is_integer(page),
       do: ~p"/documents/#{id}/file" <> "#page=#{page}"

  defp file_url(%{document_id: id}), do: ~p"/documents/#{id}/file"

  defp open_label(%{page_start: page, document_content_type: "application/pdf"})
       when is_integer(page),
       do: "Open at page #{page}"

  defp open_label(%{document_content_type: type})
       when type in ~w(application/pdf text/plain text/markdown),
       do: "Open document"

  defp open_label(_result), do: "Download original"

  defp format_exit({%{__exception__: true} = exception, _stacktrace}),
    do: Exception.message(exception)

  defp format_exit(reason), do: inspect(reason)
end
