defmodule ExSemanticSearchWeb.LibraryLive do
  @moduledoc """
  The document library: upload files (several at once) or paste text, watch
  indexing progress live, and rename, tag, re-index or delete documents.

  Uploads are stored and queued as background jobs, so closing the page
  doesn't stop indexing.
  """

  use ExSemanticSearchWeb, :live_view

  alias ExSemanticSearch.{FileParser, Store}
  alias ExSemanticSearch.Schemas.Document

  @max_entries 20
  @max_file_size 100_000_000
  @progress_throttle_ms 300

  @impl true
  def mount(_params, _session, socket) do
    if connected?(socket), do: Store.subscribe()

    {:ok,
     socket
     |> assign(:page_title, "Library")
     |> assign(progress: %{}, progress_at: %{}, editing: nil, show_paste: false)
     |> assign(filter: %{"text" => "", "tag" => ""})
     |> assign(upload_form: to_form(%{"tags" => ""}, as: :upload))
     |> assign(paste_form: paste_form())
     |> load_documents()
     |> allow_upload(:files,
       accept: FileParser.supported_extensions(),
       max_entries: @max_entries,
       max_file_size: @max_file_size
     )}
  end

  # --- Uploads and pasted text ----------------------------------------------------

  @impl true
  def handle_event("validate_upload", %{"upload" => params}, socket) do
    {:noreply, assign(socket, upload_form: to_form(params, as: :upload))}
  end

  def handle_event("cancel_upload", %{"ref" => ref}, socket) do
    {:noreply, cancel_upload(socket, :files, ref)}
  end

  def handle_event("upload", %{"upload" => params}, socket) do
    tags = Document.parse_tags(params["tags"])

    results =
      consume_uploaded_entries(socket, :files, fn %{path: path}, entry ->
        {:ok, {entry.client_name, Store.create_from_file(path, entry.client_name, tags: tags)}}
      end)

    socket =
      if results == [] do
        put_flash(socket, :error, "Choose one or more files first.")
      else
        socket
        |> report_uploads(results)
        |> assign(upload_form: to_form(%{"tags" => ""}, as: :upload))
        |> load_documents()
      end

    {:noreply, socket}
  end

  def handle_event("toggle_paste", _params, socket) do
    {:noreply, update(socket, :show_paste, &(!&1))}
  end

  def handle_event("validate_paste", %{"paste" => params}, socket) do
    {:noreply, assign(socket, paste_form: to_form(params, as: :paste))}
  end

  def handle_event("paste", %{"paste" => params}, socket) do
    tags = Document.parse_tags(params["tags"])

    case Store.create_from_text(params["title"] || "", params["content"] || "", tags: tags) do
      {:ok, doc} ->
        {:noreply,
         socket
         |> put_flash(:info, "\"#{doc.title}\" added. Indexing has started.")
         |> assign(paste_form: paste_form(), show_paste: false)
         |> load_documents()}

      {:error, {:duplicate, doc}} ->
        {:noreply,
         put_flash(socket, :error, "This text is already in your library as \"#{doc.title}\".")}

      {:error, message} ->
        {:noreply, put_flash(socket, :error, message)}
    end
  end

  # --- Document actions -------------------------------------------------------------

  def handle_event("filter", %{"filter" => filter}, socket) do
    {:noreply, assign(socket, filter: Map.merge(socket.assigns.filter, filter))}
  end

  def handle_event("edit", %{"id" => id}, socket) do
    with_document(socket, id, fn doc ->
      form = to_form(%{"title" => doc.title, "tags" => Enum.join(doc.tags, ", ")}, as: :doc)
      {:noreply, assign(socket, editing: {doc.id, form})}
    end)
  end

  def handle_event("cancel_edit", _params, socket), do: {:noreply, assign(socket, editing: nil)}

  def handle_event("save", %{"id" => id, "doc" => params}, socket) do
    with_document(socket, id, fn doc ->
      attrs = %{title: params["title"], tags: Document.parse_tags(params["tags"])}

      case Store.update_document(doc, attrs) do
        {:ok, _doc} ->
          {:noreply, socket |> assign(editing: nil) |> load_documents()}

        {:error, changeset} ->
          {:noreply, put_flash(socket, :error, "Could not save: #{errors(changeset)}")}
      end
    end)
  end

  def handle_event("reindex", %{"id" => id}, socket) do
    with_document(socket, id, fn doc ->
      {:ok, _doc} = Store.reindex(doc)
      {:noreply, socket |> put_flash(:info, "Re-indexing \"#{doc.title}\".") |> load_documents()}
    end)
  end

  def handle_event("delete", %{"id" => id}, socket) do
    with {id, ""} <- Integer.parse(id),
         {:ok, doc} <- Store.delete_document(id) do
      {:noreply, socket |> put_flash(:info, "\"#{doc.title}\" deleted.") |> load_documents()}
    else
      {:error, :not_found} -> {:noreply, put_flash(socket, :error, "Document not found.")}
      _ -> {:noreply, socket}
    end
  end

  # --- Live updates -------------------------------------------------------------------

  @impl true
  def handle_info({:document_changed, %Document{} = doc}, socket) do
    {:noreply,
     socket
     |> update(:documents, &upsert(&1, doc))
     |> update(:progress, &if(doc.status == "processing", do: &1, else: Map.delete(&1, doc.id)))
     |> assign_summary()}
  end

  def handle_info({:document_deleted, id}, socket) do
    {:noreply,
     socket
     |> update(:documents, fn docs -> Enum.reject(docs, &(&1.id == id)) end)
     |> assign_summary()}
  end

  # Rate-limited so a large document doesn't flood the page with updates
  def handle_info({:ingest_progress, id, done, total}, socket) do
    now = System.monotonic_time(:millisecond)
    last = Map.get(socket.assigns.progress_at, id)

    if last == nil or done == total or now - last >= @progress_throttle_ms do
      {:noreply,
       socket
       |> update(:progress, &Map.put(&1, id, {done, total}))
       |> update(:progress_at, &Map.put(&1, id, now))}
    else
      {:noreply, socket}
    end
  end

  defp upsert(docs, doc) do
    if Enum.any?(docs, &(&1.id == doc.id)),
      do: Enum.map(docs, &if(&1.id == doc.id, do: doc, else: &1)),
      else: [doc | docs]
  end

  defp load_documents(socket) do
    socket
    |> assign(documents: Store.list_documents(), tags: Store.list_tags())
    |> assign_summary()
  end

  defp assign_summary(socket) do
    docs = socket.assigns.documents

    assign(socket,
      summary: %{
        total: length(docs),
        indexing: Enum.count(docs, &(&1.status in ~w(queued processing needs_reindex))),
        failed: Enum.count(docs, &(&1.status == "failed")),
        bytes: docs |> Enum.map(&(&1.byte_size || 0)) |> Enum.sum()
      }
    )
  end

  # Runs `fun` with the document, or ignores the event if it no longer exists
  defp with_document(socket, id, fun) do
    case find(socket, id) do
      %Document{} = doc -> fun.(doc)
      nil -> {:noreply, socket}
    end
  end

  defp find(socket, id) do
    case Integer.parse(to_string(id)) do
      {id, ""} -> Enum.find(socket.assigns.documents, &(&1.id == id))
      _ -> nil
    end
  end

  defp report_uploads(socket, results) do
    {added, rest} = Enum.split_with(results, fn {_name, r} -> match?({:ok, _}, r) end)

    {duplicates, failed} =
      Enum.split_with(rest, fn {_name, r} -> match?({:error, {:duplicate, _}}, r) end)

    socket =
      if added != [],
        do:
          put_flash(
            socket,
            :info,
            "#{plural(length(added), "file")} added. Indexing has started."
          ),
        else: socket

    problems =
      Enum.map(duplicates, fn {name, {:error, {:duplicate, doc}}} ->
        "#{name} is already in your library as \"#{doc.title}\"."
      end) ++
        Enum.map(failed, fn {name, {:error, message}} -> "#{name}: #{message}" end)

    if problems == [], do: socket, else: put_flash(socket, :error, Enum.join(problems, " "))
  end

  defp visible(documents, %{"text" => text, "tag" => tag}) do
    text = String.downcase(String.trim(text || ""))

    Enum.filter(documents, fn doc ->
      (text == "" or String.contains?(String.downcase(doc.title), text) or
         String.contains?(String.downcase(doc.filename || ""), text)) and
        (tag in [nil, ""] or tag in doc.tags)
    end)
  end

  # --- Rendering ------------------------------------------------------------------

  @impl true
  def render(assigns) do
    assigns = assign(assigns, :visible_documents, visible(assigns.documents, assigns.filter))

    ~H"""
    <Layouts.app flash={@flash} active={:library} wide>
      <section class="space-y-4">
        <div class="flex flex-wrap items-end justify-between gap-2">
          <h1 class="text-2xl font-bold">Library</h1>
          <p class="text-sm text-base-content/60" id="library-summary">
            {plural(@summary.total, "document")} · {format_bytes(@summary.bytes)}
            <span :if={@summary.indexing > 0}> · {@summary.indexing} indexing</span>
            <span :if={@summary.failed > 0} class="text-error"> · {@summary.failed} failed</span>
          </p>
        </div>

        <div class="card border border-base-300 bg-base-100 p-4">
          <.form
            for={@upload_form}
            id="upload-form"
            phx-submit="upload"
            phx-change="validate_upload"
            class="space-y-3"
          >
            <label for={@uploads.files.ref} class="block text-sm font-semibold">
              Add files
              <span class="font-normal text-base-content/60">({accepted_label()}, up to {@uploads.files.max_entries} at once, {div(
                @uploads.files.max_file_size,
                1_000_000
              )} MB each)</span>
            </label>
            <.live_file_input upload={@uploads.files} class="file-input file-input-bordered w-full" />

            <div
              :for={entry <- @uploads.files.entries}
              class="flex items-center gap-3 rounded-lg border border-base-300 bg-base-200 p-2"
            >
              <.icon name="hero-document" class="size-5 text-primary" />
              <span class="flex-1 truncate text-sm font-medium">{entry.client_name}</span>
              <progress value={entry.progress} max="100" class="progress progress-primary w-24">
                {entry.progress}%
              </progress>
              <button
                type="button"
                phx-click="cancel_upload"
                phx-value-ref={entry.ref}
                class="btn btn-xs btn-ghost"
                aria-label={"Remove #{entry.client_name}"}
              >
                <.icon name="hero-x-mark" class="size-4" />
              </button>
              <p :for={err <- upload_errors(@uploads.files, entry)} class="text-sm text-error">
                {upload_error_to_string(err)}
              </p>
            </div>

            <p :for={err <- upload_errors(@uploads.files)} class="text-sm text-error">
              {upload_error_to_string(err)}
            </p>

            <div class="flex flex-wrap items-end gap-3">
              <div class="min-w-60 flex-1">
                <.input
                  field={@upload_form[:tags]}
                  type="text"
                  label="Tags (optional, comma-separated)"
                  placeholder="contracts, client x"
                />
              </div>
              <button type="submit" class="btn btn-primary" disabled={@uploads.files.entries == []}>
                Add {if @uploads.files.entries == [],
                  do: "files",
                  else: plural(length(@uploads.files.entries), "file")}
              </button>
            </div>
          </.form>

          <div class="divider my-2"></div>

          <button
            type="button"
            phx-click="toggle_paste"
            class="btn btn-sm btn-ghost w-fit"
            id="toggle-paste"
          >
            <.icon
              name={if @show_paste, do: "hero-chevron-down", else: "hero-chevron-right"}
              class="size-4"
            /> Paste text instead
          </button>

          <.form
            :if={@show_paste}
            for={@paste_form}
            id="paste-form"
            phx-submit="paste"
            phx-change="validate_paste"
            class="mt-2 space-y-3"
          >
            <.input field={@paste_form[:title]} type="text" label="Title" phx-debounce="300" />
            <.input
              field={@paste_form[:content]}
              type="textarea"
              label="Content"
              rows="8"
              phx-debounce="300"
              placeholder="Paste document text here. Markdown headings (# Title) are recognised."
            />
            <.input field={@paste_form[:tags]} type="text" label="Tags (optional)" />
            <button type="submit" class="btn btn-primary">Add text</button>
          </.form>
        </div>
      </section>

      <section class="space-y-3">
        <.form
          for={to_form(@filter, as: :filter)}
          id="library-filter"
          phx-change="filter"
          class="flex flex-wrap gap-2"
        >
          <input
            type="search"
            name="filter[text]"
            value={@filter["text"]}
            placeholder="Filter by title or file name"
            class="input input-sm input-bordered w-64"
            aria-label="Filter documents"
            phx-debounce="200"
          />
          <select
            :if={@tags != []}
            name="filter[tag]"
            class="select select-sm select-bordered w-auto"
            aria-label="Filter by tag"
          >
            <option value="">All tags</option>
            <option :for={tag <- @tags} value={tag} selected={tag == @filter["tag"]}>{tag}</option>
          </select>
        </.form>

        <p :if={@documents == []} class="text-sm text-base-content/60" id="no-documents">
          No documents yet. Add files above, or import a folder with <code class="text-xs">mix search.ingest PATH</code>.
        </p>

        <div :if={@documents != []} class="overflow-x-auto rounded-box border border-base-300">
          <table class="table table-sm" id="documents-list">
            <thead>
              <tr>
                <th>Title</th>
                <th>Type</th>
                <th class="text-right">Pages</th>
                <th class="text-right">Chunks</th>
                <th class="text-right">Size</th>
                <th>Added</th>
                <th>Status</th>
                <th><span class="sr-only">Actions</span></th>
              </tr>
            </thead>
            <tbody>
              <%= for doc <- @visible_documents do %>
                <tr :if={editing?(@editing, doc)} id={"doc-#{doc.id}"}>
                  <td colspan="8">
                    <.form
                      for={elem(@editing, 1)}
                      id={"edit-#{doc.id}"}
                      phx-submit="save"
                      phx-value-id={doc.id}
                      class="flex flex-wrap items-end gap-3"
                    >
                      <div class="min-w-64 flex-1">
                        <.input field={elem(@editing, 1)[:title]} type="text" label="Title" />
                      </div>
                      <div class="min-w-48 flex-1">
                        <.input field={elem(@editing, 1)[:tags]} type="text" label="Tags" />
                      </div>
                      <button type="submit" class="btn btn-sm btn-primary">Save</button>
                      <button type="button" phx-click="cancel_edit" class="btn btn-sm btn-ghost">Cancel</button>
                    </.form>
                    <p class="mt-1 text-xs text-base-content/60">
                      Changing the title re-indexes the document, since titles are part of what is searched.
                    </p>
                  </td>
                </tr>
                <tr :if={!editing?(@editing, doc)} id={"doc-#{doc.id}"}>
                  <td class="max-w-80">
                    <div class="font-medium">{doc.title}</div>
                    <div
                      :if={doc.filename && doc.filename != doc.title}
                      class="truncate text-xs text-base-content/60"
                    >
                      {doc.filename}
                    </div>
                    <div :if={doc.tags != []} class="mt-1 flex flex-wrap gap-1">
                      <span :for={tag <- doc.tags} class="badge badge-ghost badge-xs">{tag}</span>
                    </div>
                  </td>
                  <td><span class="badge badge-outline badge-sm">{file_type(doc)}</span></td>
                  <td class="text-right tabular-nums">{doc.page_count || "—"}</td>
                  <td class="text-right tabular-nums">{doc.chunk_count}</td>
                  <td class="text-right tabular-nums whitespace-nowrap">
                    {format_bytes(doc.byte_size)}
                  </td>
                  <td class="whitespace-nowrap">{Calendar.strftime(doc.inserted_at, "%Y-%m-%d")}</td>
                  <td class="min-w-36"><.status doc={doc} progress={@progress[doc.id]} /></td>
                  <td>
                    <div class="flex justify-end gap-1">
                      <a
                        :if={doc.storage_key}
                        href={~p"/documents/#{doc.id}/file"}
                        target="_blank"
                        rel="noopener"
                        class="btn btn-xs btn-ghost"
                        title="Open original"
                      >
                        <.icon name="hero-arrow-top-right-on-square" class="size-4" />
                        <span class="sr-only">Open {doc.title}</span>
                      </a>
                      <button
                        phx-click="edit"
                        phx-value-id={doc.id}
                        class="btn btn-xs btn-ghost"
                        title="Rename or tag"
                      >
                        <.icon name="hero-pencil-square" class="size-4" />
                        <span class="sr-only">Edit {doc.title}</span>
                      </button>
                      <button
                        :if={doc.status in ~w(ready failed)}
                        phx-click="reindex"
                        phx-value-id={doc.id}
                        class="btn btn-xs btn-ghost"
                        title="Re-index"
                      >
                        <.icon name="hero-arrow-path" class="size-4" />
                        <span class="sr-only">Re-index {doc.title}</span>
                      </button>
                      <button
                        phx-click="delete"
                        phx-value-id={doc.id}
                        data-confirm={"Delete \"#{doc.title}\" and its stored file?"}
                        class="btn btn-xs btn-ghost text-error"
                        title="Delete"
                      >
                        <.icon name="hero-trash" class="size-4" />
                        <span class="sr-only">Delete {doc.title}</span>
                      </button>
                    </div>
                  </td>
                </tr>
              <% end %>
            </tbody>
          </table>
        </div>
        <p
          :if={@documents != [] and @visible_documents == []}
          class="text-sm text-base-content/60"
        >
          No documents match the filter.
        </p>
      </section>
    </Layouts.app>
    """
  end

  attr :doc, Document, required: true
  attr :progress, :any, default: nil

  defp status(%{doc: %{status: "ready"}} = assigns) do
    ~H"""
    <span class="badge badge-success badge-sm">Ready</span>
    """
  end

  defp status(%{doc: %{status: "failed"}} = assigns) do
    ~H"""
    <span class="badge badge-error badge-sm">Failed</span>
    <p class="mt-1 max-w-64 text-xs text-error">{@doc.error}</p>
    """
  end

  defp status(%{doc: %{status: "processing"}, progress: {done, total}} = assigns)
       when total > 0 do
    assigns = assign(assigns, percent: trunc(done / total * 100))

    ~H"""
    <div class="flex items-center gap-2">
      <progress class="progress progress-primary w-20" value={@percent} max="100"></progress>
      <span class="text-xs tabular-nums">{@percent}%</span>
    </div>
    """
  end

  defp status(%{doc: %{status: "processing"}} = assigns) do
    ~H"""
    <span class="badge badge-info badge-sm gap-1">
      <.icon name="hero-arrow-path" class="size-3 animate-spin" /> Reading
    </span>
    """
  end

  defp status(%{doc: %{status: "needs_reindex"}} = assigns) do
    ~H"""
    <span class="badge badge-info badge-sm" title="Searchable; being updated to the current model">
      Updating
    </span>
    """
  end

  defp status(assigns) do
    ~H"""
    <span class="badge badge-ghost badge-sm">Queued</span>
    """
  end

  # --- Helpers ----------------------------------------------------------------------

  defp editing?({id, _form}, %{id: id}), do: true
  defp editing?(_editing, _doc), do: false

  defp paste_form, do: to_form(%{"title" => "", "content" => "", "tags" => ""}, as: :paste)

  defp accepted_label do
    FileParser.supported_extensions()
    |> Enum.map(&(&1 |> String.trim_leading(".") |> String.upcase()))
    |> Enum.reject(&(&1 == "HTM"))
    |> Enum.join(", ")
  end

  defp file_type(%{filename: nil}), do: "TEXT"

  defp file_type(%{filename: name}),
    do: name |> FileParser.extension() |> String.trim_leading(".") |> String.upcase()

  defp plural(1, word), do: "1 #{word}"
  defp plural(n, word), do: "#{n} #{word}s"

  defp format_bytes(nil), do: "—"
  defp format_bytes(b) when b >= 1_000_000_000, do: "#{Float.round(b / 1_000_000_000, 1)} GB"
  defp format_bytes(b) when b >= 1_000_000, do: "#{Float.round(b / 1_000_000, 1)} MB"
  defp format_bytes(b) when b >= 1_000, do: "#{round(b / 1_000)} KB"
  defp format_bytes(b), do: "#{b} B"

  defp upload_error_to_string(:too_large),
    do: "File is too large (max #{div(@max_file_size, 1_000_000)} MB)."

  defp upload_error_to_string(:too_many_files), do: "Up to #{@max_entries} files at a time."

  defp upload_error_to_string(:not_accepted),
    do: "Unsupported file type. Accepted: #{accepted_label()}."

  defp upload_error_to_string(err), do: "Upload error: #{inspect(err)}"

  defp errors(changeset) do
    changeset
    |> Ecto.Changeset.traverse_errors(fn {msg, _opts} -> msg end)
    |> Enum.map_join("; ", fn {field, msgs} -> "#{field} #{Enum.join(msgs, ", ")}" end)
  end
end
