defmodule ExSemanticSearchWeb.SearchLiveTest do
  use ExSemanticSearchWeb.ConnCase

  import Phoenix.LiveViewTest

  alias ExSemanticSearch.Store

  # Real search runs ML inference, which exceeds the default 100ms
  @async_timeout 20_000

  setup do
    ExSemanticSearch.Cache.invalidate_all()
    :ok
  end

  test "renders the search form and points an empty library to the library page", %{conn: conn} do
    {:ok, view, _html} = live(conn, ~p"/")

    assert has_element?(view, "#search-form input[type='search']")
    assert has_element?(view, "#empty-library a[href='/documents']")
  end

  test "submitting a query puts it in the URL and shows results", %{conn: conn} do
    {:ok, _doc} =
      Store.ingest_document("Space Doc", "The rocket launched into orbit around the moon.")

    {:ok, view, _html} = live(conn, ~p"/")

    view |> form("#search-form", search: %{query: "rocket orbit"}) |> render_submit()
    assert_patch(view, ~p"/?q=rocket+orbit")

    html = render_async(view, @async_timeout)
    assert html =~ "Space Doc"
    assert html =~ "Strong match" or html =~ "Possible match"
    assert html =~ ~r/1 result · [\d.]+ s/
    assert has_element?(view, "mark", "rocket")
  end

  test "a bookmarked search URL runs the search", %{conn: conn} do
    {:ok, _doc} =
      Store.ingest_document("Space Doc", "The rocket launched into orbit around the moon.")

    {:ok, view, _html} = live(conn, ~p"/?q=moon+orbit")

    assert render_async(view, @async_timeout) =~ "Space Doc"
  end

  test "says so when nothing matches", %{conn: conn} do
    {:ok, view, _html} = live(conn, ~p"/?q=quantum+gardening")

    assert render_async(view, @async_timeout) =~
             "No matching passages found for &quot;quantum gardening&quot;."
  end

  test "warns when even the best result is a weak match", %{conn: conn} do
    {:ok, _doc} =
      Store.ingest_document("Recipes", "Knead the dough and bake the bread until golden.")

    {:ok, view, _html} = live(conn, ~p"/?q=quarterly+cloud+revenue+growth")

    render_async(view, @async_timeout)
    assert has_element?(view, "#no-strong-match")
  end

  test "rejects punctuation-only queries", %{conn: conn} do
    {:ok, view, _html} = live(conn, ~p"/?q=%3F%21")
    assert render(view) =~ "Please enter a meaningful search query."
  end

  test "renders document text as text, never as HTML", %{conn: conn} do
    {:ok, _doc} =
      Store.ingest_document(
        "Markup",
        "<script>alert('pwned')</script> <b>payment</b> terms apply"
      )

    {:ok, view, _html} = live(conn, ~p"/?q=payment+terms")
    html = render_async(view, @async_timeout)

    refute html =~ "<script>alert"
    assert html =~ "&lt;script&gt;alert"
    assert html =~ "&lt;b&gt;"
  end

  test "shows the page and links to it for PDF results", %{conn: conn} do
    path =
      ExSemanticSearch.TestPDF.write!([
        "Supply Agreement\n\nThis agreement starts on the effective date and runs for five years.",
        "Insurance\n\nThe supplier maintains automobile liability insurance with a limit of " <>
          "one million dollars per accident.",
        "Notices\n\nNotices must be in writing and sent by registered mail."
      ])

    on_exit(fn -> File.rm(path) end)

    {:ok, doc} =
      Store.create_from_file(path, "contract.pdf", title: "Supply Agreement", process: :sync)

    {:ok, view, _html} = live(conn, ~p"/?q=automobile+liability+insurance+limit")
    html = render_async(view, @async_timeout)

    assert html =~ ~r/pp?\. \d+/
    assert has_element?(view, ~s(a[href^="/documents/#{doc.id}/file#page="]), "Open at page")
  end

  test "filters by document through the URL", %{conn: conn} do
    {:ok, space} = Store.ingest_document("Space Doc", "The rocket launched into orbit.")
    {:ok, _other} = Store.ingest_document("Rocket Recipes", "A rocket salad with lemon dressing.")

    {:ok, view, _html} = live(conn, ~p"/?q=rocket&docs=#{space.id}")
    html = render_async(view, @async_timeout)

    assert html =~ "Space Doc"
    refute has_element?(view, "#search-results", "Rocket Recipes")
    assert has_element?(view, "button", "Clear filters")
  end

  test "shows surrounding text on request", %{conn: conn} do
    text =
      Enum.map_join(1..80, " ", &"Clause #{&1} sets out obligation number #{&1} of the parties.")

    {:ok, _doc} = Store.ingest_document("Long Contract", text)

    {:ok, view, _html} = live(conn, ~p"/?q=obligation+number+40")
    render_async(view, @async_timeout)

    view |> element("article:first-of-type button", "Show surrounding text") |> render_click()
    assert render(view) =~ "Hide surrounding text"
  end

  test "shows ten results at a time", %{conn: conn} do
    # Long enough for more than 20 chunks, so a second page exists
    for i <- 1..4 do
      text =
        Enum.map_join(1..150, " ", &"Report #{i} section #{&1} discusses revenue and growth.")

      {:ok, _} = Store.ingest_document("Report #{i}", text)
    end

    {:ok, view, _html} = live(conn, ~p"/?q=revenue+growth")
    render_async(view, @async_timeout)

    assert view |> element("#search-results") |> render() |> count_articles() == 10
    view |> element("#load-more") |> render_click()
    assert view |> element("#search-results") |> render() |> count_articles() > 10
  end

  defp count_articles(html), do: length(Regex.scan(~r/<article /, html))
end
