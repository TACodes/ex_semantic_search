defmodule ExSemanticSearchWeb.DocumentFileController do
  @moduledoc """
  Serves a document's original file.

  PDFs and plain text open in the browser (so `#page=N` links jump to the
  page); everything else, including HTML, is downloaded. Stored HTML is never
  rendered inline: it would run in this app's origin. Inline responses are
  also sandboxed with a Content-Security-Policy.
  """

  use ExSemanticSearchWeb, :controller

  alias ExSemanticSearch.{Storage, Store}

  @inline_types ~w(application/pdf text/plain text/markdown)

  def show(conn, %{"id" => id}) do
    with {id, ""} <- Integer.parse(id),
         %{storage_key: key} = doc when is_binary(key) <- Store.get_document(id),
         true <- Storage.exists?(key) do
      inline? = doc.content_type in @inline_types

      conn
      |> put_resp_header("x-content-type-options", "nosniff")
      |> put_resp_header(
        "content-security-policy",
        "sandbox; default-src 'none'; style-src 'unsafe-inline'"
      )
      |> put_resp_header("cache-control", "private, max-age=3600")
      |> send_download({:file, Storage.path(key)},
        filename: doc.filename || "document",
        content_type: response_type(doc.content_type),
        disposition: if(inline?, do: :inline, else: :attachment),
        charset: if(text?(doc.content_type), do: "utf-8")
      )
    else
      _ ->
        conn
        |> put_status(:not_found)
        |> put_view(html: ExSemanticSearchWeb.ErrorHTML)
        |> render(:"404")
    end
  end

  # Markdown is shown as plain text
  defp response_type("text/markdown"), do: "text/plain"
  defp response_type(nil), do: "application/octet-stream"
  defp response_type(type), do: type

  defp text?(type), do: type in ~w(text/plain text/markdown text/html)
end
