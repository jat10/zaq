defmodule Zaq.Channels.DeliveredAttachments do
  @moduledoc """
  Reads delivered source files after current message and source authorization.

  Engine owns conversation/connector identity and returns an authorized stored
  descriptor and fresh source actor. Source metadata is refreshed before redeeming
  its current handle. Browser inputs never supply a provider locator or capability.
  """

  alias Zaq.Agent.Tools.General.DecodeBase64
  alias Zaq.Channels.DataSourceBridge
  alias Zaq.Channels.Materializers.DataSourceDocument
  alias Zaq.Contracts.Record
  alias Zaq.Contracts.Record.Provenance
  alias Zaq.Event
  alias Zaq.Materialization

  @doc "Returns bytes and download metadata for a session-derived caller, or a safe unavailable error."
  def read(request, context \\ %{}) when is_map(request) and is_map(context) do
    router = Map.get(context, :node_router, Zaq.NodeRouter)

    event =
      Event.new(
        Map.take(request, [:consumer, :scope, :conversation_id, :message_id, :attachment_index]),
        :engine,
        actor: Map.get(context, :actor),
        opts: [action: :read_delivered_attachment, confidential: true]
      )

    with %{response: {:ok, %{descriptor: descriptor, source_context: trusted}}} <-
           router.dispatch(event),
         {:ok, locator} <- DataSourceDocument.source_locator(descriptor),
         trusted = Map.merge(trusted, Map.take(context, [:node_router, :config])),
         {:ok, %{record: %Record{kind: :file} = current}} <-
           DataSourceBridge.get_file(
             locator["provider"],
             %{"config_id" => to_string(locator["config_id"]), "file_id" => locator["file_id"]},
             trusted
           ),
         {:ok, claims} <- Provenance.verify(current),
         true <-
           claims["provider"] == locator["provider"] and
             claims["config_id"] == locator["config_id"] and
             claims["provider_record_id"] == locator["file_id"],
         {:ok, %{record: materialized}} <-
           Materialization.materialize(
             current.materialization_handle,
             trusted,
             "File unavailable"
           ),
         {:ok, bytes} <- content_bytes(materialized) do
      {:ok,
       %{
         content: bytes,
         filename: materialized.name || current.name || "attachment",
         content_type: materialized.mime_type || current.mime_type || "application/octet-stream"
       }}
    else
      _ -> {:error, :file_unavailable}
    end
  end

  defp content_bytes(%Record{content: content, attributes: attributes}) when is_binary(content) do
    case Map.get(attributes, "encoding", Map.get(attributes, :encoding)) do
      "base64" ->
        case Jido.Exec.run(DecodeBase64, %{data: content, variant: "standard"}, %{}) do
          {:ok, %{decoded: bytes}} -> {:ok, bytes}
          _ -> {:error, :file_unavailable}
        end

      encoding when encoding in [nil, "binary", "utf-8"] ->
        {:ok, content}

      _ ->
        {:error, :file_unavailable}
    end
  end

  defp content_bytes(_record), do: {:error, :file_unavailable}
end
