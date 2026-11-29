defmodule ExSemanticSearchWeb.SearchLiveTest do
  use ExSemanticSearchWeb.ConnCase

  import Phoenix.LiveViewTest

  alias ExSemanticSearch.Store
  alias ExSemanticSearchWeb.SearchLive

  # Real search/ingest runs ML inference, which exceeds the default 100ms
  @async_timeout 10_000

  test "renders search page", %{conn: conn} do
    {:ok, view, _html} = live(conn, ~p"/")

    assert has_element?(view, "#search-form")
    assert has_element?(view, "#doc-form")
    assert has_element?(view, "#documents-list")
  end

  test "search form is present with input and submit button", %{conn: conn} do
    {:ok, view, _html} = live(conn, ~p"/")

    assert has_element?(view, "#search-form input[type='text']")
    assert has_element?(view, "#search-form button[type='submit']")
  end

  test "document form has title and content fields", %{conn: conn} do
    {:ok, view, _html} = live(conn, ~p"/")

    assert has_element?(view, "#doc-form input[type='text']")
    assert has_element?(view, "#doc-form textarea")
  end

  test "file upload input is present", %{conn: conn} do
    {:ok, view, _html} = live(conn, ~p"/")

    assert has_element?(view, "#doc-form input[type='file']")
  end

  test "empty search does not trigger searching state", %{conn: conn} do
    {:ok, view, _html} = live(conn, ~p"/")

    view |> form("#search-form", search: %{query: ""}) |> render_submit()

    refute has_element?(view, "p", "Computing embeddings")
  end

  test "search shows searching state, then renders results", %{conn: conn} do
    {:ok, _doc} =
      Store.ingest_document("Space Doc", "The rocket launched into orbit around the moon.")

    {:ok, view, _html} = live(conn, ~p"/")

    html = view |> form("#search-form", search: %{query: "rocket orbit"}) |> render_submit()
    assert html =~ "Searching..."

    html = render_async(view, @async_timeout)
    assert html =~ "The rocket launched into orbit around the moon."
    assert html =~ "Space Doc"
    assert html =~ "% relevant"
    refute html =~ "Searching..."
  end

  test "search with no matches says so instead of prompting for a query", %{conn: conn} do
    {:ok, view, _html} = live(conn, ~p"/")

    view |> form("#search-form", search: %{query: "quantum gardening"}) |> render_submit()

    html = render_async(view, @async_timeout)
    assert html =~ "No matching passages found for &quot;quantum gardening&quot;."
    refute html =~ "Enter a query above"
  end

  test "ingest requires title and content", %{conn: conn} do
    {:ok, view, _html} = live(conn, ~p"/")

    view |> form("#doc-form", doc: %{title: "", content: ""}) |> render_submit()

    assert render(view) =~ "Title and content are required."
  end

  test "ingest shows ingesting state, then adds the document", %{conn: conn} do
    {:ok, view, _html} = live(conn, ~p"/")

    html =
      view
      |> form("#doc-form", doc: %{title: "Fresh Doc", content: "Some content to ingest"})
      |> render_submit()

    assert html =~ "Ingesting..."

    html = render_async(view, @async_timeout)
    assert html =~ "Document ingested successfully."
    assert html =~ "Fresh Doc"
    refute html =~ "Ingesting..."
    assert [%{title: "Fresh Doc"}] = Store.list_documents()
  end

  test "uploading a file ingests it, titled after the filename", %{conn: conn} do
    {:ok, view, _html} = live(conn, ~p"/")

    upload =
      file_input(view, "#doc-form", :document_file, [
        %{
          name: "release-notes.txt",
          content: "Version two adds hybrid search.",
          type: "text/plain"
        }
      ])

    render_upload(upload, "release-notes.txt")
    view |> form("#doc-form", doc: %{title: "", content: ""}) |> render_submit()

    html = render_async(view, @async_timeout)
    assert html =~ "Document ingested successfully."
    assert [%{title: "release-notes"}] = Store.list_documents()
  end

  test "an upload that fails parsing shows the reason", %{conn: conn} do
    {:ok, view, _html} = live(conn, ~p"/")

    upload =
      file_input(view, "#doc-form", :document_file, [
        %{name: "broken.txt", content: <<0xFF, 0xFE, 0xFD>>, type: "text/plain"}
      ])

    render_upload(upload, "broken.txt")
    view |> form("#doc-form", doc: %{title: "Broken", content: ""}) |> render_submit()

    html = render_async(view, @async_timeout)
    assert html =~ "Failed to ingest document: File content is not valid UTF-8 text"
    assert Store.list_documents() == []
  end

  test "a second ingest while one is running is ignored", %{conn: conn} do
    {:ok, view, _html} = live(conn, ~p"/")

    view
    |> form("#doc-form", doc: %{title: "First", content: "First document content"})
    |> render_submit()

    render_submit(view, "ingest", %{doc: %{title: "Second", content: "Second document"}})

    render_async(view, @async_timeout)
    assert [%{title: "First"}] = Store.list_documents()
  end

  test "delete document removes it from the list", %{conn: conn} do
    embedding = List.duplicate(0.0, 384)

    {:ok, doc} =
      Store.insert_document_with_chunks(%{title: "To Delete"}, [
        %{chunk_text: "chunk", chunk_meta: %{}, embedding: embedding}
      ])

    {:ok, view, html} = live(conn, ~p"/")
    assert html =~ "To Delete"

    view |> element("#doc-#{doc.id} button", "Delete") |> render_click()

    html = render(view)
    refute html =~ "To Delete"
    assert html =~ "Document deleted."
  end

  test "documents list shows ingested documents", %{conn: conn} do
    embedding = List.duplicate(0.0, 384)

    {:ok, _doc1} =
      Store.insert_document_with_chunks(%{title: "Alpha Doc"}, [
        %{chunk_text: "chunk", chunk_meta: %{}, embedding: embedding}
      ])

    {:ok, _doc2} =
      Store.insert_document_with_chunks(%{title: "Beta Doc"}, [
        %{chunk_text: "chunk", chunk_meta: %{}, embedding: embedding}
      ])

    {:ok, _view, html} = live(conn, ~p"/")
    assert html =~ "Alpha Doc"
    assert html =~ "Beta Doc"
  end

  test "query too long shows error flash", %{conn: conn} do
    {:ok, view, _html} = live(conn, ~p"/")

    long_query = String.duplicate("a", 1001)
    view |> form("#search-form", search: %{query: long_query}) |> render_submit()

    assert render(view) =~ "Query is too long"
  end

  test "title too long shows error flash", %{conn: conn} do
    {:ok, view, _html} = live(conn, ~p"/")

    long_title = String.duplicate("a", 256)

    view
    |> form("#doc-form", doc: %{title: long_title, content: "Some content"})
    |> render_submit()

    assert render(view) =~ "Title is too long"
  end

  test "delete with a malformed id shows an error instead of crashing", %{conn: conn} do
    {:ok, view, _html} = live(conn, ~p"/")

    assert render_click(view, "delete_document", %{"id" => "not-an-id"}) =~
             "Failed to delete document."
  end

  test "delete of a missing document shows not found", %{conn: conn} do
    {:ok, view, _html} = live(conn, ~p"/")

    assert render_click(view, "delete_document", %{"id" => "999999"}) =~ "Document not found."
  end

  describe "async callbacks" do
    # Failures can't be triggered through the real pipeline, so the
    # callbacks are exercised directly with a bare socket.
    setup do
      socket = %Phoenix.LiveView.Socket{
        assigns: %{
          __changed__: %{},
          flash: %{},
          searching: true,
          ingesting: true,
          ingest_progress: nil,
          last_progress_at: nil
        }
      }

      %{socket: socket}
    end

    test "search exit clears searching state and shows the error", %{socket: socket} do
      reason = {%RuntimeError{message: "something went wrong"}, []}

      {:noreply, socket} = SearchLive.handle_async(:search, {:exit, reason}, socket)

      refute socket.assigns.searching
      assert socket.assigns.flash["error"] == "Search failed: something went wrong"
    end

    test "ingest exit clears ingesting state and shows the error", %{socket: socket} do
      {:noreply, socket} = SearchLive.handle_async(:ingest, {:exit, :killed}, socket)

      refute socket.assigns.ingesting
      assert socket.assigns.flash["error"] == "Failed to ingest document: :killed"
    end

    test "ingest progress is recorded", %{socket: socket} do
      {:noreply, socket} = SearchLive.handle_info({:ingest_progress, 5, 10}, socket)

      assert socket.assigns.ingest_progress == {5, 10}
    end
  end

  test "all-punctuation query shows error flash", %{conn: conn} do
    {:ok, view, _html} = live(conn, ~p"/")

    view |> form("#search-form", search: %{query: "!!??..."}) |> render_submit()

    assert render(view) =~ "Please enter a meaningful search query."
  end
end
