defmodule ZaqWeb.WidgetFileController do
  @moduledoc "Serves ZAQ-owned attachment downloads using the existing widget identity session."
  use ZaqWeb, :controller

  alias Zaq.Event
  alias Zaq.NodeRouter

  def options(conn, _params) do
    conn
    |> download_headers()
    |> put_resp_header("access-control-allow-methods", "GET, OPTIONS")
    |> put_resp_header("access-control-allow-headers", "Authorization, X-Widget-Page-Id")
    |> send_resp(:no_content, "")
  end

  def show(conn, params) do
    conn = download_headers(conn)

    with ["Bearer " <> proof] when byte_size(proof) in 1..200_000 <-
           get_req_header(conn, "authorization"),
         [page_id] when byte_size(page_id) in 1..255 <- get_req_header(conn, "x-widget-page-id") do
      params
      |> Map.take(["widget_id", "conversation_id", "message_id", "attachment_index"])
      |> Map.merge(%{"proof" => proof, "page_id" => page_id})
      |> Event.new(:channels, opts: [action: :download_widget_attachment, confidential: true])
      |> NodeRouter.dispatch()
      |> respond(conn)
    else
      _ -> unavailable(conn, :forbidden)
    end
  end

  defp respond(
         %{response: {:ok, %{content: bytes, filename: filename, content_type: type}}},
         conn
       ),
       do:
         send_download(conn, {:binary, bytes},
           filename: filename,
           content_type: type,
           disposition: :attachment
         )

  defp respond(%{response: {:error, :unauthorized}}, conn), do: unavailable(conn, :forbidden)
  defp respond(_event, conn), do: unavailable(conn, :not_found)

  defp unavailable(conn, status), do: conn |> put_status(status) |> text("File unavailable")

  defp download_headers(conn) do
    conn
    |> put_resp_header("cache-control", "private, no-store")
    |> put_resp_header("x-content-type-options", "nosniff")
    |> put_resp_header("access-control-allow-origin", "*")
    |> put_resp_header("access-control-expose-headers", "Content-Disposition, Content-Type")
  end
end
