defmodule ZaqWeb.DeliveredFileController do
  @moduledoc "Serves delivered attachments using the current BO session and source policy."
  use ZaqWeb, :controller

  alias Zaq.Event
  alias Zaq.NodeRouter

  def show(conn, params) do
    conn =
      conn
      |> put_resp_header("cache-control", "private, no-store")
      |> put_resp_header("x-content-type-options", "nosniff")

    with {index, ""} when index in 0..127 <- Integer.parse(params["attachment_index"]),
         request = %{
           consumer: :bo,
           conversation_id: params["conversation_id"],
           message_id: params["message_id"],
           attachment_index: index
         },
         %{response: {:ok, %{content: bytes, filename: filename, content_type: content_type}}} <-
           request
           |> Event.new(:channels,
             actor: %{user_id: conn.assigns.current_user.id},
             opts: [action: :read_delivered_attachment, confidential: true]
           )
           |> NodeRouter.dispatch() do
      send_download(conn, {:binary, bytes},
        filename: filename,
        content_type: content_type,
        disposition: :attachment
      )
    else
      _ -> conn |> put_status(:not_found) |> text("File unavailable")
    end
  end
end
