defmodule ExSemanticSearchWeb.SearchLive do
  @moduledoc """
  Main LiveView providing hybrid semantic + keyword search, document ingestion
  (via text paste or file upload), and document management.
  """

  use ExSemanticSearchWeb, :live_view

  alias ExSemanticSearch.{FileParser, Search, Store}

  @max_query_length 1_000
  @max_title_length 255
  @default_search_limit 10
  @default_per_doc_limit 3
  @max_file_size 20_000_000
  @progress_throttle_ms 200

  @impl true
  def mount(_params, _session, socket) do
    {:ok,
     socket
     |> assign(:search_form, to_form(%{"query" => ""}, as: :search))
     |> assign(:results, [])
     |> assign(:last_query, nil)
     |> assign(:documents, Store.list_documents())
     |> assign(:searching, false)
     |> reset_ingest_state()
     |> allow_upload(:document_file,
       accept: FileParser.supported_extensions(),
       max_entries: 1,
       max_file_size: @max_file_size
     )}
  end

  @impl true
  def handle_event("search", %{"search" => %{"query" => query}}, socket) do
    query = String.trim(query)

    cond do
      query == "" ->
        {:noreply, assign(socket, results: [], last_query: nil)}

      String.length(query) > @max_query_length ->
        {:noreply,
         put_flash(socket, :error, "Query is too long (max #{@max_query_length} characters).")}

      String.match?(query, ~r/^[\p{P}\p{S}\s]+$/u) ->
        {:noreply, put_flash(socket, :error, "Please enter a meaningful search query.")}

      true ->
        # Cancel any in-flight search; start_async also ignores its result if it still arrives
        {:noreply,
         socket
         |> assign(searching: true, results: [], last_query: query)
         |> cancel_async(:search)
         |> start_async(:search, fn -> run_search(query) end)}
    end
  end

  def handle_event("validate_doc", %{"doc" => doc_params}, socket) do
    {:noreply, assign(socket, :doc_form, to_form(doc_params, as: :doc))}
  end

  def handle_event("cancel_upload", %{"ref" => ref}, socket) do
    {:noreply, cancel_upload(socket, :document_file, ref)}
  end

  # The submit button is disabled while ingesting; guard against duplicate events anyway
  def handle_event("ingest", _params, %{assigns: %{ingesting: true}} = socket) do
    {:noreply, socket}
  end

  def handle_event("ingest", %{"doc" => %{"title" => title, "content" => content}}, socket) do
    with {:ok, title} <- resolve_title(socket, String.trim(title)),
         {:ok, source} <- take_upload_or_content(socket, title, String.trim(content)) do
      lv = self()
      progress_fn = fn {done, total} -> send(lv, {:ingest_progress, done, total}) end

      {:noreply,
       socket
       |> assign(:ingesting, true)
       |> start_async(:ingest, fn -> ingest(title, source, progress_fn) end,
         supervisor: ExSemanticSearch.TaskSupervisor
       )}
    else
      {:error, message} -> {:noreply, put_flash(socket, :error, message)}
    end
  end

  def handle_event("delete_document", %{"id" => id}, socket) do
    with {id, ""} <- Integer.parse(id),
         {:ok, _} <- Store.delete_document(id) do
      {:noreply,
       socket
       |> assign(:documents, Store.list_documents())
       |> put_flash(:info, "Document deleted.")}
    else
      {:error, :not_found} -> {:noreply, put_flash(socket, :error, "Document not found.")}
      _ -> {:noreply, put_flash(socket, :error, "Failed to delete document.")}
    end
  end

  @impl true
  def handle_async(:search, {:ok, results}, socket) do
    {:noreply, assign(socket, results: results, searching: false)}
  end

  def handle_async(:search, {:exit, reason}, socket) do
    {:noreply,
     socket
     |> assign(:searching, false)
     |> put_flash(:error, "Search failed: #{format_exit(reason)}")}
  end

  def handle_async(:ingest, {:ok, {:ok, _doc}}, socket) do
    {:noreply,
     socket
     |> reset_ingest_state()
     |> assign(:documents, Store.list_documents())
     |> put_flash(:info, "Document ingested successfully.")}
  end

  def handle_async(:ingest, {:ok, {:error, %Ecto.Changeset{} = changeset}}, socket) do
    {:noreply,
     socket
     |> reset_ingest_state(keep_form: true)
     |> put_flash(:error, "Failed to ingest document: #{inspect(changeset.errors)}")}
  end

  def handle_async(:ingest, {:ok, {:error, message}}, socket) when is_binary(message) do
    {:noreply,
     socket
     |> reset_ingest_state(keep_form: true)
     |> put_flash(:error, "Failed to ingest document: #{message}")}
  end

  def handle_async(:ingest, {:exit, reason}, socket) do
    {:noreply,
     socket
     |> reset_ingest_state(keep_form: true)
     |> put_flash(:error, "Failed to ingest document: #{format_exit(reason)}")}
  end

  @impl true
  def handle_info({:ingest_progress, done, total}, socket) do
    now = System.monotonic_time(:millisecond)
    last = socket.assigns.last_progress_at

    # Rate-limit progress updates to avoid excessive LiveView DOM patches.
    # Always send the first update (last == nil) and the final one (done == total).
    if last == nil or done == total or now - last >= @progress_throttle_ms do
      {:noreply, assign(socket, ingest_progress: {done, total}, last_progress_at: now)}
    else
      {:noreply, socket}
    end
  end

  @impl true
  def render(assigns) do
    ~H"""
    <Layouts.app flash={@flash}>
      <div class="space-y-10">
        <%!-- Search Section --%>
        <section>
          <h2 class="text-2xl font-bold mb-4">Semantic Search</h2>
          <.form for={@search_form} id="search-form" phx-submit="search" class="flex gap-3 items-end">
            <div class="flex-1">
              <.input
                field={@search_form[:query]}
                type="text"
                placeholder="Ask a question..."
                aria-label="Search query"
              />
            </div>
            <button
              type="submit"
              class="btn btn-primary h-10 px-6"
              disabled={@searching}
            >
              {if @searching, do: "Searching...", else: "Search"}
            </button>
          </.form>

          <div id="search-results" class="mt-6 space-y-4">
            <p :if={@searching} class="text-base-content/60 animate-pulse">
              Computing embeddings and searching...
            </p>

            <div
              :for={result <- @results}
              id={"result-#{result.id}"}
              class="card bg-base-200 p-4 rounded-lg border border-base-300"
            >
              <div class="flex justify-between items-start mb-2">
                <span class="text-xs font-medium text-base-content/60">
                  {result.document_title}
                </span>
                <span class={[
                  "badge badge-soft font-semibold",
                  if(result.relevance >= 70, do: "badge-success", else: "badge-warning")
                ]}>
                  {result.relevance}% relevant
                </span>
              </div>
              <p class="text-sm leading-relaxed">{result.chunk_text}</p>
            </div>

            <p :if={@results == [] and not @searching} class="text-base-content/50 text-sm">
              {if @last_query,
                do: "No matching passages found for \"#{@last_query}\".",
                else: "Enter a query above to search your documents."}
            </p>
          </div>
        </section>

        <%!-- Add Document Section --%>
        <section>
          <h2 class="text-2xl font-bold mb-4">Add Document</h2>
          <.form
            for={@doc_form}
            id="doc-form"
            phx-submit="ingest"
            phx-change="validate_doc"
            class="space-y-4"
          >
            <.input
              field={@doc_form[:title]}
              type="text"
              label="Title"
              placeholder="Document title (auto-filled from filename if empty)"
              phx-debounce="300"
            />

            <%!-- File Upload --%>
            <div class="space-y-2">
              <label
                for={@uploads.document_file.ref}
                class="block text-sm font-semibold leading-6"
              >
                Upload File (PDF, TXT, or MD)
              </label>
              <div class="flex items-center gap-4">
                <.live_file_input
                  upload={@uploads.document_file}
                  class="file-input file-input-bordered w-full"
                />
              </div>

              <div
                :for={entry <- @uploads.document_file.entries}
                class="flex items-center gap-3 p-2 rounded-lg bg-base-200 border border-base-300"
              >
                <.icon name="hero-document" class="size-5 text-primary" />
                <span class="flex-1 text-sm font-medium">{entry.client_name}</span>
                <progress value={entry.progress} max="100" class="progress progress-primary w-24">
                  {entry.progress}%
                </progress>
                <button
                  type="button"
                  phx-click="cancel_upload"
                  phx-value-ref={entry.ref}
                  class="btn btn-xs btn-ghost"
                  aria-label="Cancel upload"
                >
                  <.icon name="hero-x-mark" class="size-4" />
                </button>
              </div>

              <p :for={err <- upload_errors(@uploads.document_file)} class="text-sm text-error">
                {upload_error_to_string(err)}
              </p>
            </div>

            <div class="divider text-sm text-base-content/50">OR paste text below</div>

            <.input
              field={@doc_form[:content]}
              type="textarea"
              label="Content"
              placeholder="Paste document text here..."
              rows="6"
              phx-debounce="300"
            />
            <button
              type="submit"
              class="btn btn-primary px-6"
              disabled={@ingesting}
            >
              {ingest_button_label(@ingesting, @ingest_progress)}
            </button>
          </.form>
        </section>

        <%!-- Documents List Section --%>
        <section>
          <h2 class="text-2xl font-bold mb-4">Documents</h2>
          <div id="documents-list" class="space-y-3">
            <p :if={@documents == []} class="text-base-content/50 text-sm">
              No documents ingested yet.
            </p>

            <div
              :for={doc <- @documents}
              id={"doc-#{doc.id}"}
              class="flex items-center justify-between p-3 rounded-lg bg-base-200 border border-base-300"
            >
              <div>
                <span class="font-medium">{doc.title}</span>
                <span class="text-xs text-base-content/50 ml-2">
                  {Calendar.strftime(doc.inserted_at, "%Y-%m-%d %H:%M")}
                </span>
              </div>
              <button
                phx-click="delete_document"
                phx-value-id={doc.id}
                data-confirm="Are you sure you want to delete this document?"
                class="btn btn-sm btn-error btn-outline"
              >
                Delete
              </button>
            </div>
          </div>
        </section>
      </div>
    </Layouts.app>
    """
  end

  defp run_search(query) do
    results =
      Search.hybrid_search(query,
        limit: @default_search_limit,
        per_document_limit: @default_per_doc_limit
      )

    # Express each score relative to the top hit so the UI can show a percentage
    max_score =
      case results do
        [top | _] -> top.rrf_score
        [] -> 1.0
      end

    Enum.map(results, fn r ->
      Map.put(r, :relevance, Float.round(r.rrf_score / max_score * 100, 1))
    end)
  end

  defp reset_ingest_state(socket, opts \\ []) do
    socket =
      if Keyword.get(opts, :keep_form, false),
        do: socket,
        else: assign(socket, :doc_form, to_form(%{"title" => "", "content" => ""}, as: :doc))

    assign(socket, ingesting: false, ingest_progress: nil, last_progress_at: nil)
  end

  # Falls back to the uploaded file's name when no title is given
  defp resolve_title(socket, "") do
    case socket.assigns.uploads.document_file.entries do
      [entry | _] -> resolve_title(socket, Path.rootname(entry.client_name))
      [] -> {:ok, ""}
    end
  end

  defp resolve_title(_socket, title) do
    if String.length(title) > @max_title_length do
      {:error, "Title is too long (max #{@max_title_length} characters)."}
    else
      {:ok, title}
    end
  end

  # Uploaded files are copied out of LiveView's temp storage (which is removed
  # once consumed) so parsing can run in the async task instead of blocking the
  # LiveView. Plug.Upload deletes the copy if this process dies first.
  defp take_upload_or_content(socket, title, content) do
    uploaded =
      consume_uploaded_entries(socket, :document_file, fn %{path: path}, entry ->
        copy = Plug.Upload.random_file!("ex_semantic_search_upload")
        File.cp!(path, copy)
        {:ok, {:file, copy, FileParser.extension(entry.client_name)}}
      end)

    case uploaded do
      [file] ->
        {:ok, file}

      [] when title == "" or content == "" ->
        {:error, "Title and content are required."}

      [] ->
        with :ok <- FileParser.validate_length(content), do: {:ok, {:text, content}}
    end
  end

  defp ingest(title, {:text, text}, progress_fn) do
    Store.ingest_document(title, text, progress_fn: progress_fn)
  end

  defp ingest(title, {:file, path, extension}, progress_fn) do
    with {:ok, text} <- FileParser.parse(path, extension) do
      Store.ingest_document(title, text, progress_fn: progress_fn)
    end
  after
    File.rm(path)
  end

  defp ingest_button_label(false, _progress), do: "Ingest Document"

  defp ingest_button_label(true, {done, total}),
    do: "Ingesting... #{done}/#{total} chunks (#{trunc(done / max(total, 1) * 100)}%)"

  defp ingest_button_label(true, _progress), do: "Ingesting..."

  defp upload_error_to_string(:too_large),
    do: "File is too large (max #{div(@max_file_size, 1_000_000)}MB)."

  defp upload_error_to_string(:too_many_files), do: "Only one file can be uploaded at a time."

  defp upload_error_to_string(:not_accepted),
    do: "Invalid file type. Accepted: #{Enum.join(FileParser.supported_extensions(), ", ")}"

  defp upload_error_to_string(err), do: "Upload error: #{inspect(err)}"

  defp format_exit({%{__exception__: true} = exception, _stacktrace}),
    do: Exception.message(exception)

  defp format_exit(reason), do: inspect(reason)
end
