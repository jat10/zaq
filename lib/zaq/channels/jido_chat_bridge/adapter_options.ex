defmodule Zaq.Channels.JidoChatBridge.AdapterOptions do
  @moduledoc """
  Builds credential and declared transport options for Jido chat adapters.

  File preparation translates the plan's resolved requirements into supported
  adapter options without resolving settings again.
  """

  alias Jido.Chat.Adapter

  @doc "Returns the adapter credential options for `provider` from a connection map or config."
  @spec build(atom() | String.t() | nil, map()) :: keyword()
  def build(_provider, connection) when is_map(connection) do
    [url: value(connection, :url), token: value(connection, :token)]
  end

  @doc "Adds resolved file limits only when the adapter declares them configurable."
  @spec build(atom() | String.t() | nil, map(), module()) :: keyword()
  def build(provider, connection, adapter) do
    opts = build(provider, connection)
    requirements = Map.get(connection, :transport_requirements)

    case requirements do
      %{max_attachment_bytes: limit} when is_integer(limit) and limit > 0 ->
        if Adapter.capabilities(adapter)[:configurable_max_file_size] == :native,
          do: Keyword.put(opts, :max_file_size, limit),
          else: opts

      _ ->
        opts
    end
  end

  defp value(connection, key),
    do: Map.get(connection, key) || Map.get(connection, Atom.to_string(key))
end
