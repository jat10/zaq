defmodule Zaq.Channels.DeliveredAttachments do
  @moduledoc """
  Reads delivered source files after current message and source authorization.

  Engine owns conversation/connector identity and returns an authorized stored
  descriptor and fresh source actor. Source metadata is refreshed before redeeming
  its current handle. Browser inputs never supply a provider locator or capability.
  """

  alias Zaq.Channels.DataSourceBridge
  alias Zaq.Channels.Materializers.DataSourceDocument
  alias Zaq.Contracts.Record
  alias Zaq.Contracts.Record.Provenance
  alias Zaq.Event
  alias Zaq.Materialization

  @doc "Returns authorized content; preview reads may defer known image/PDF bytes to the authenticated HTTP view."
  def read(request, context \\ %{}, opts \\ []) when is_map(request) and is_map(context) do
    case authorized_source(request, context) do
      {:ok, current, trusted} ->
        if opts[:preview] == true and
             current.mime_type in [
               "application/pdf",
               "image/png",
               "image/jpeg",
               "image/gif",
               "image/webp"
             ] do
          {:ok,
           %{
             content: nil,
             filename: current.name || "attachment",
             content_type: current.mime_type,
             size: current.size
           }}
        else
          read_content(current, trusted)
        end

      _ ->
        {:error, :file_unavailable}
    end
  end

  defp read_content(current, trusted) do
    with {:ok, %{record: materialized}} <-
           Materialization.materialize(
             current.materialization_handle,
             trusted,
             "File unavailable"
           ),
         {:ok, bytes} <- Materialization.content_bytes(materialized) do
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

  @doc "Requests the authorized attachment with streamed delivery; materialization selects acquisition."
  @spec stream(map(), map(), map()) :: term()
  def stream(request, context, sink) do
    case authorized_source(request, context) do
      {:ok, current, trusted} ->
        Materialization.materialize(
          current.materialization_handle,
          trusted,
          "File unavailable",
          %{},
          %{
            prefer_stream: true,
            sink: sink,
            metadata: %{filename: current.name, content_type: current.mime_type}
          }
        )

      _ ->
        {:error, :file_unavailable}
    end
  end

  defp authorized_source(request, context) do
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
             claims["provider_record_id"] == locator["file_id"] do
      {:ok, current, trusted}
    else
      _ -> {:error, :file_unavailable}
    end
  end
end
