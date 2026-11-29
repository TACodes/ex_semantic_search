defmodule ExSemanticSearchWeb.LibraryLiveTest do
  use ExSemanticSearchWeb.ConnCase
  use Oban.Testing, repo: ExSemanticSearch.Repo

  import Phoenix.LiveViewTest

  alias ExSemanticSearch.Store
  alias ExSemanticSearch.Workers.IngestWorker

  @data Path.join([__DIR__, "..", "..", "data"]) |> Path.expand()

  defp upload(view, files) do
    entries =
      Enum.map(files, fn {name, content, type} ->
        %{name: name, content: content, type: type}
      end)

    input = file_input(view, "#upload-form", :files, entries)
    Enum.each(entries, &render_upload(input, &1.name))
    input
  end

  test "shows an empty library", %{conn: conn} do
    {:ok, view, _html} = live(conn, ~p"/documents")

    assert has_element?(view, "#upload-form input[type='file']")
    assert has_element?(view, "#no-documents")
  end

  test "uploads several files at once and queues them", %{conn: conn} do
    {:ok, view, _html} = live(conn, ~p"/documents")

    upload(view, [
      {"notes.txt", "Meeting notes about the budget.", "text/plain"},
      {"plan.md", "# Plan\n\nShip the product in March.", "text/markdown"}
    ])

    html = view |> form("#upload-form", upload: %{tags: "Work, 2024"}) |> render_submit()

    assert html =~ "2 files added. Indexing has started."
    assert has_element?(view, "#documents-list td", "notes")
    assert has_element?(view, "#documents-list .badge", "Queued")
    assert has_element?(view, "#documents-list .badge", "work")

    for doc <- Store.list_documents() do
      assert doc.tags == ["work", "2024"]
      assert_enqueued(worker: IngestWorker, args: %{document_id: doc.id})
    end
  end

  test "reports files already in the library", %{conn: conn} do
    {:ok, _} = Store.create_from_text("Existing", "Same content.", process: :none)
    {:ok, view, _html} = live(conn, ~p"/documents")

    upload(view, [{"copy.txt", "Same content.", "text/plain"}])
    html = view |> form("#upload-form", upload: %{tags: ""}) |> render_submit()

    assert html =~ "copy.txt is already in your library as &quot;Existing&quot;."
  end

  test "reports files whose content doesn't match their type", %{conn: conn} do
    {:ok, view, _html} = live(conn, ~p"/documents")

    upload(view, [{"fake.pdf", "not really a pdf", "application/pdf"}])
    html = view |> form("#upload-form", upload: %{tags: ""}) |> render_submit()

    assert html =~ "fake.pdf: File content does not match the .pdf format"
  end

  test "adds pasted text", %{conn: conn} do
    {:ok, view, _html} = live(conn, ~p"/documents")

    view |> element("#toggle-paste") |> render_click()

    html =
      view
      |> form("#paste-form",
        paste: %{title: "Policy", content: "Remote work is allowed.", tags: ""}
      )
      |> render_submit()

    assert html =~ "&quot;Policy&quot; added."
    assert has_element?(view, "#documents-list td", "Policy")
  end

  test "updates status live while a document is indexed", %{conn: conn} do
    {:ok, doc} = Store.create_from_text("Live", "Text to index.", process: :none)
    {:ok, view, _html} = live(conn, ~p"/documents")
    assert has_element?(view, "#doc-#{doc.id} .badge", "Queued")

    send(view.pid, {:document_changed, %{doc | status: "processing"}})
    send(view.pid, {:ingest_progress, doc.id, 5, 10})
    assert has_element?(view, "#doc-#{doc.id}", "50%")

    {:ok, _} = Store.process(doc)
    assert render(view) =~ "Ready"
  end

  test "shows why a document failed", %{conn: conn} do
    {:ok, doc} = Store.create_from_text("Broken", "Text.", process: :none)
    Store.mark_failed(doc, "This PDF has no text layer")

    {:ok, view, _html} = live(conn, ~p"/documents")
    assert has_element?(view, "#doc-#{doc.id}", "This PDF has no text layer")
    assert has_element?(view, "#doc-#{doc.id} button[title='Re-index']")
  end

  test "renames and tags a document", %{conn: conn} do
    {:ok, doc} = Store.ingest_document("Old", "Some text.")
    {:ok, view, _html} = live(conn, ~p"/documents")

    view |> element("#doc-#{doc.id} button[title='Rename or tag']") |> render_click()

    view
    |> form("#edit-#{doc.id}", doc: %{title: "New name", tags: "legal, nda"})
    |> render_submit()

    assert has_element?(view, "#doc-#{doc.id}", "New name")
    assert %{title: "New name", tags: ["legal", "nda"]} = Store.get_document(doc.id)
  end

  test "deletes a document", %{conn: conn} do
    {:ok, doc} = Store.ingest_document("Temporary", "Some text.")
    {:ok, view, _html} = live(conn, ~p"/documents")

    view |> element("#doc-#{doc.id} button[title='Delete']") |> render_click()

    refute has_element?(view, "#doc-#{doc.id}")
    assert render(view) =~ "&quot;Temporary&quot; deleted."
  end

  test "filters the list by title", %{conn: conn} do
    {:ok, _} = Store.create_from_text("Alpha contract", "A.", process: :none)
    {:ok, _} = Store.create_from_text("Beta report", "B.", process: :none)
    {:ok, view, _html} = live(conn, ~p"/documents")

    view |> form("#library-filter", filter: %{text: "contract"}) |> render_change()

    assert has_element?(view, "#documents-list", "Alpha contract")
    refute has_element?(view, "#documents-list", "Beta report")
  end

  describe "original files" do
    test "PDFs open in the browser, sandboxed", %{conn: conn} do
      path = Path.join([@data, "eval", "cuad-master-supply-agreement.pdf"])
      {:ok, doc} = Store.create_from_file(path, "contract.pdf", process: :none)

      conn = get(conn, ~p"/documents/#{doc.id}/file")

      assert response(conn, 200) == File.read!(path)
      assert get_resp_header(conn, "content-type") == ["application/pdf"]
      assert [~s(inline; filename="contract.pdf")] = get_resp_header(conn, "content-disposition")
      assert [csp] = get_resp_header(conn, "content-security-policy")
      assert csp =~ "sandbox"
    end

    test "HTML is downloaded, never rendered in the app", %{conn: conn} do
      html_path = Path.join(System.tmp_dir!(), "page-#{System.unique_integer([:positive])}.html")
      File.write!(html_path, "<html><body><script>alert(1)</script><p>Hello</p></body></html>")
      on_exit(fn -> File.rm(html_path) end)

      {:ok, doc} = Store.create_from_file(html_path, "page.html", process: :none)
      conn = get(conn, ~p"/documents/#{doc.id}/file")

      assert [disposition] = get_resp_header(conn, "content-disposition")
      assert disposition =~ "attachment"
    end

    test "returns 404 for an unknown document", %{conn: conn} do
      assert conn |> get(~p"/documents/999999/file") |> response(404)
      assert conn |> get(~p"/documents/abc/file") |> response(404)
    end
  end
end
