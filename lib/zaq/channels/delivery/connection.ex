defmodule Zaq.Channels.Delivery.Connection do
  @moduledoc """
  Resolves origin connector identity for upserts, text and attachment delivery.

  Upserts retain the exact provider-scoped configuration and its connection details.
  Text retains the bridge's connection details and legacy unconfigured fallback.
  Planned attachments freeze the selected outbound transport, settings and options.
  BO web delivery uses a virtual connection; widget delivery remains connector scoped.
  """

  alias Zaq.Channels.Bridge

  @doc """
  Returns the origin configuration and details for an upsert, without outbound selection.

  Explicit IDs use exact provider lookup and retain its errors. Only unscoped BO
  web upserts can fall back to a virtual configuration when lookup fails.
  """
  def for_upsert(outgoing, lookup \\ Bridge) do
    with {:ok, origin} <- origin_connection(outgoing, lookup, :upsert) do
      {:ok, origin, lookup.fetch_connection_details_for_config(origin)}
    end
  end

  @doc "Resolves one connection without changing the origin identity on Outgoing."
  def select(outgoing, bridge, opts) do
    lookup = lookup_module(opts)

    planned? = planned_delivery?(outgoing, bridge)

    case origin_connection(outgoing, lookup, :delivery) do
      {:ok, :virtual} ->
        details =
          Map.merge(
            %{provider: outgoing.provider, kind: :retrieval, settings: %{}},
            lookup.fetch_connection_details(outgoing.provider)
          )

        {:ok, delivery_details(details, outgoing, opts, planned?)}

      {:ok, origin} ->
        select_transport(origin, outgoing, bridge, lookup, opts, planned?)

      {:error, {:channel_not_configured, _}} = error ->
        unconfigured_connection(error, outgoing, lookup, planned?)

      error ->
        error
    end
  end

  defp lookup_module(opts) when is_list(opts),
    do:
      Keyword.get(opts, :bridge_module) || Keyword.get(opts, :communication_bridge_module, Bridge)

  defp lookup_module(_opts), do: Bridge

  defp planned_delivery?(outgoing, bridge),
    do:
      outgoing.attachments != [] and Code.ensure_loaded?(bridge) and
        function_exported?(bridge, :execute_delivery_step, 3)

  defp unconfigured_connection(error, outgoing, lookup, planned?) do
    if planned? or not is_nil(Map.get(outgoing.routing_context || %{}, :channel_config_id)),
      do: error,
      else: {:ok, lookup.fetch_connection_details(outgoing.provider)}
  end

  defp origin_connection(outgoing, lookup, operation) do
    case Map.get(outgoing.routing_context || %{}, :channel_config_id) do
      nil ->
        provider_origin(outgoing.provider, lookup, operation)

      id when is_integer(id) and id > 0 ->
        selected_origin(outgoing.provider, id, lookup, operation)

      _ ->
        {:error, :invalid_connector_id}
    end
  end

  defp provider_origin(provider, _lookup, :delivery) when provider in [:web, "web"],
    do: {:ok, :virtual}

  defp provider_origin(provider, lookup, operation) do
    provider
    |> lookup.fetch_channel_config()
    |> normalize_provider_origin(provider, operation)
  end

  defp normalize_provider_origin({:error, _}, provider, :upsert) when provider in [:web, "web"],
    do: {:ok, %{provider: "web"}}

  defp normalize_provider_origin(response, _provider, _operation), do: response

  defp selected_origin(provider, id, lookup, :upsert),
    do: lookup.fetch_channel_config(provider, id)

  defp selected_origin(provider, id, _lookup, :delivery) do
    with {:ok, origin} <- Bridge.fetch_channel_config_by_id(id),
         :ok <- validate_origin(origin, provider),
         do: {:ok, origin}
  end

  defp select_transport(origin, outgoing, bridge, lookup, opts, true) do
    with :ok <- validate_origin(origin, outgoing.provider),
         {:ok, selected} <- outbound_connection(origin, bridge) do
      details =
        selected
        |> Map.take([:id, :provider, :kind, :settings])
        |> Map.merge(lookup.fetch_connection_details_for_config(selected))

      {:ok, delivery_details(details, outgoing, opts, true)}
    end
  end

  defp select_transport(origin, _outgoing, _bridge, lookup, _opts, false),
    do: {:ok, lookup.fetch_connection_details_for_config(origin)}

  defp delivery_details(details, outgoing, opts, true),
    do: Map.merge(details, %{opts: opts, delivery_channel_id: outgoing.channel_id})

  defp delivery_details(details, _outgoing, _opts, false), do: details

  defp validate_origin(config, provider) do
    platform = Bridge.provider_to_bridge_key(config.provider) || config.provider

    if config.kind in [:retrieval, "retrieval"] and
         (to_string(platform) == to_string(provider) or
            to_string(config.provider) == to_string(provider)),
       do: :ok,
       else: {:error, :connector_mismatch}
  end

  defp outbound_connection(origin, bridge) do
    if function_exported?(bridge, :outbound_connection, 1),
      do: bridge.outbound_connection(origin),
      else: {:ok, origin}
  end
end
