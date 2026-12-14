defmodule Zaq.Channels.Delivery.Preflight do
  @moduledoc """
  Checks proposed attachment metadata against the selected delivery connection.

  Uses the final delivery resolver and planner without acquiring content, sending
  messages or recording delivery outcomes. Only bounded error facts leave Channels.
  A fit is provisional: delivery still rechecks permissions and acquired bytes.
  """

  alias Zaq.Channels.{Bridge, TransportRequirements}
  alias Zaq.Channels.Delivery.{Attachments, Connection}
  alias Zaq.Engine.Messages.Outgoing

  @byte_limits [
    :max_attachment_bytes,
    :max_attachment_bytes_per_message,
    :max_encoded_message_bytes,
    :max_upload_request_bytes
  ]
  @connection_errors [
    :invalid_connector_id,
    :connector_mismatch,
    :channel_disabled,
    :channel_archived,
    :channel_config_not_found,
    :ambiguous_connector,
    :missing_connection_details,
    :unsupported,
    :capabilities_unavailable
  ]

  @doc "Validates metadata only, returning safe selection facts or an actionable rejection."
  @spec check(Outgoing.t(), module(), keyword()) :: {:ok, map()} | {:error, map()}
  def check(%Outgoing{} = outgoing, bridge, opts) do
    with {:ok, connection} <- Connection.select(outgoing, bridge, opts),
         {:ok, snapshot} <- snapshot(bridge, connection),
         {:ok, requirements} <- TransportRequirements.resolve(snapshot, connection) do
      case Attachments.build_plan(outgoing, requirements) do
        {:ok, _plan} -> {:ok, %{status: :metadata_validated}}
        {:error, reason} -> {:error, plan_error(reason, outgoing.attachments, requirements)}
      end
    else
      {:error, reason} -> {:error, configuration_error(reason)}
    end
  rescue
    _ -> {:error, configuration_error(:capabilities_unavailable)}
  catch
    _, _ -> {:error, configuration_error(:capabilities_unavailable)}
  end

  defp snapshot(bridge, connection) do
    case Bridge.capability_snapshot_for_connection(bridge, connection) do
      {:ok, snapshot} -> {:ok, snapshot}
      _ -> {:error, :capabilities_unavailable}
    end
  end

  defp plan_error({:attachment_limit_exceeded, index, reason}, records, requirements) do
    records
    |> record_error(index, reason)
    |> Map.put(:limits, Map.take(requirements, @byte_limits ++ [:max_attachments_per_message]))
  end

  defp plan_error({:invalid_attachment, index, reason}, records, _requirements),
    do: record_error(records, index, reason)

  defp plan_error(_reason, _records, _requirements),
    do: %{
      reason: :invalid_attachment_metadata,
      message: "Correct the file metadata and retry selection."
    }

  defp record_error(records, index, reason) do
    record = Enum.at(records, index)

    %{
      reason: reason,
      attachment_index: index,
      record_id: record.id,
      filename: record.name,
      size_bytes: record.size,
      message:
        "File selection failed. Choose files within the destination limits and retry; no files were selected by this call."
    }
  end

  defp configuration_error({:invalid_configuration, _}),
    do: %{
      reason: :invalid_configuration,
      message: "Correct the destination file delivery settings and retry selection."
    }

  defp configuration_error({:unresolved_capabilities, _}),
    do: %{
      reason: :unresolved_capabilities,
      message:
        "Configure the destination's required file delivery capabilities and retry selection."
    }

  defp configuration_error({:channel_not_configured, _}),
    do: configuration_error(:channel_config_not_found)

  defp configuration_error(reason) when reason in @connection_errors,
    do: %{
      reason: reason,
      message:
        "Check the selected destination connector and its file delivery capabilities, then retry selection."
    }

  defp configuration_error(_), do: configuration_error(:capabilities_unavailable)
end
