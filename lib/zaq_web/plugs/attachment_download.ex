defmodule ZaqWeb.Plugs.AttachmentDownload do
  @moduledoc "Streams BO chat test attachments through the current BO session and shared web command."

  import Plug.Conn
  alias WebWidget.Embedding.Download
  alias Zaq.{Event, NodeRouter}
  alias ZaqWeb.BOSession
  alias ZaqWeb.Chat.BridgeClient

  def init(opts), do: opts

  def call(conn, _opts) do
    params = conn.path_params
    actor = %{user_id: conn.assigns.current_user.id}
    nonce = get_session(conn, :bo_session_nonce)

    with {index, ""} when index in 0..127 <- Integer.parse(params["attachment_index"] || ""),
         {:ok, %{attachment_stream: transfer}} <-
           BridgeClient.dispatch_command(
             %{
               type: :attachment_download,
               request_id: Ecto.UUID.generate(),
               conversation_id: params["conversation_id"],
               params: %{message_id: params["message_id"], attachment_index: index}
             },
             actor,
             consumer: :bo,
             attachment_sink: %{owner: self(), reference: make_ref()}
           ) do
      {authorized?, cleanup} = BOSession.stream_validator(nonce, fn -> current_session(actor) end)

      try do
        Download.stream(conn, transfer, authorized?, preview: conn.query_params["preview"] == "1")
      after
        cleanup.()
      end
    else
      _ ->
        conn
        |> put_resp_header("cache-control", "private, no-store")
        |> send_resp(404, "File unavailable")
    end
  end

  defp current_session(actor) do
    event =
      Event.new(%{}, :engine,
        actor: actor,
        opts: [action: :bo_session_status, confidential: true]
      )

    case NodeRouter.dispatch(event) do
      %{response: {:ok, status}} -> status
      _ -> nil
    end
  end
end
