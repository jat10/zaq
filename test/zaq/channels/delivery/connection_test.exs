defmodule Zaq.Channels.Delivery.ConnectionTest do
  use Zaq.DataCase, async: true
  use ExUnitProperties

  import Zaq.ChannelDeliveryFixtures, only: [with_mattermost_file_limit: 1]

  alias Zaq.Channels.{Api, Bridge, EmailBridge, JidoChatBridge}
  alias Zaq.Channels.Delivery.Connection
  alias Zaq.Contracts.Record
  alias Zaq.Engine.ChannelConfig
  alias Zaq.Engine.Messages.Outgoing
  alias Zaq.Event

  defmodule LegacyBridge do
    def send_reply(outgoing, connection) do
      send(self(), {:legacy_send, outgoing, connection})
      {:ok, %{message_id: "legacy"}}
    end
  end

  defmodule LegacyLookup do
    def bridge_for(_), do: LegacyBridge
    defdelegate fetch_channel_config(provider), to: Bridge
    defdelegate fetch_connection_details(provider), to: Bridge
    defdelegate fetch_connection_details_for_config(config), to: Bridge
  end

  defmodule RejectingBridge do
    def execute_delivery_step(_, _, _), do: raise("must not execute")
    def outbound_connection(_), do: {:error, :selected_outbound_unavailable}
  end

  defmodule OriginBridge do
    def send_reply(outgoing, details) do
      send(self(), {:origin_final, outgoing, details})
      {:ok, %{message_id: "final"}}
    end

    def upsert_message(config, request, details) do
      send(self(), {:origin_upsert, config, request, details})
      {:ok, %{message_id: "status"}}
    end
  end

  defmodule OriginLookup do
    def bridge_for(_), do: OriginBridge
    defdelegate fetch_channel_config(provider), to: Bridge
    defdelegate fetch_channel_config(provider, id), to: Bridge
    defdelegate fetch_connection_details(provider), to: Bridge
    defdelegate fetch_connection_details_for_config(config), to: Bridge
  end

  defmodule UnavailableLookup do
    def bridge_for(_), do: OriginBridge
    def fetch_channel_config(_), do: {:error, :ambiguous_connector}
    defdelegate fetch_connection_details(provider), to: Bridge
    defdelegate fetch_connection_details_for_config(config), to: Bridge
  end

  test "upserts and final text share exact explicit and provider-default origin details" do
    selected = connector("discord")

    for id <- [nil, selected.id], action <- [:deliver_outgoing, :upsert_message] do
      {result, queries} =
        Zaq.QueryRecorder.capture(fn -> connection_event(outgoing(:discord, id), action) end)

      assert {:ok, _} = result.response
      assert Enum.count(queries, &(&1.source == "channel_configs")) == 1
      assert_origin_callback(action, selected)
    end
  end

  test "two widgets retain the requested connector for upserts and final text" do
    :ok = Zaq.System.set_global_base_url("https://zaq.example.test")
    connector("web_widget")
    selected = connector("web_widget")

    for action <- [:deliver_outgoing, :upsert_message] do
      assert {:ok, _} = connection_event(outgoing(:web_widget, selected.id), action).response
      assert_origin_callback(action, selected)

      assert {:error, :ambiguous_connector} =
               connection_event(outgoing(:web_widget, nil), action).response
    end

    refute_received {:origin_final, _, _}
    refute_received {:origin_upsert, _, _, _}
  end

  property "malformed IDs fail before either API transport callback" do
    check all(id <- one_of([string(:alphanumeric), integer(-100..0)])) do
      for action <- [:deliver_outgoing, :upsert_message] do
        assert {:error, :invalid_connector_id} =
                 connection_event(outgoing(:discord, id), action).response
      end

      refute_received {:origin_final, _, _}
      refute_received {:origin_upsert, _, _, _}
    end
  end

  test "upserts and final delivery retain their selected-connector error contracts" do
    connector("discord")
    disabled = connector("discord", %{enabled: false})
    {:ok, archived} = connector("discord") |> ChannelConfig.archive()
    wrong = connector("mattermost")

    for {id, final_error, upsert_error} <- [
          {2_000_000_000, :channel_config_not_found, {:channel_not_configured, :discord}},
          {disabled.id, :channel_disabled, :connector_mismatch},
          {archived.id, :channel_archived, {:channel_not_configured, :discord}},
          {wrong.id, :connector_mismatch, :connector_mismatch}
        ] do
      assert {:error, ^final_error} =
               connection_event(outgoing(:discord, id), :deliver_outgoing).response

      assert {:error, ^upsert_error} =
               connection_event(outgoing(:discord, id), :upsert_message).response
    end

    refute_received {:origin_final, _, _}
    refute_received {:origin_upsert, _, _, _}
  end

  test "ambiguous provider defaults fail on both paths without a fallback" do
    connector("discord")
    connector("discord")

    for action <- [:deliver_outgoing, :upsert_message] do
      assert {:error, :ambiguous_connector} =
               connection_event(outgoing(:discord, nil), action).response
    end

    refute_received {:origin_final, _, _}
    refute_received {:origin_upsert, _, _, _}
  end

  test "missing and disabled-only defaults preserve text fallback and upsert rejection" do
    for disabled? <- [false, true] do
      if disabled?, do: connector("discord", %{enabled: false})

      assert {:ok, _} = connection_event(outgoing(:discord, nil), :deliver_outgoing).response
      assert_received {:origin_final, _, details}
      assert details == Bridge.fetch_connection_details(:discord)

      assert {:error, {:channel_not_configured, :discord}} =
               connection_event(outgoing(:discord, nil), :upsert_message).response
    end

    refute_received {:origin_upsert, _, _, _}
  end

  test "virtual BO upserts and final text preserve their distinct config-free callback inputs" do
    for provider <- [:web, "web"], lookup <- [OriginLookup, UnavailableLookup] do
      assert {:ok, _} =
               connection_event(outgoing(provider, nil), :deliver_outgoing, lookup).response

      assert_received {:origin_final, _, %{}}

      assert {:ok, _} =
               connection_event(outgoing(provider, nil), :upsert_message, lookup).response

      assert_received {:origin_upsert, %{provider: "web"} = config, _, details}
      refute Map.has_key?(config, :id)
      assert details == Bridge.fetch_connection_details_for_config(config)
    end

    for action <- [:deliver_outgoing, :upsert_message] do
      assert {:error, :invalid_connector_id} =
               connection_event(outgoing(:web, "bad"), action).response
    end
  end

  test "upserts retain IMAP origin while planned final delivery selects bound SMTP" do
    smtp = connector("email:smtp")
    connector("email:smtp")

    imap =
      connector("email:imap", %{
        settings: %{
          "imap" => %{
            "smtp_config_id" => smtp.id,
            "selected_mailboxes" => ["INBOX"]
          }
        }
      })

    outgoing = with_file(outgoing(:"email:imap", imap.id))

    assert {:ok, _} = connection_event(outgoing, :upsert_message).response
    assert_origin_callback(:upsert_message, imap)
    assert {:ok, frozen} = Connection.select(outgoing, EmailBridge, [])
    assert frozen.id == smtp.id
    assert frozen.settings == smtp.settings
    assert outgoing.routing_context.channel_config_id == imap.id

    alias_outgoing = outgoing(:email, smtp.id)
    assert {:ok, _} = Connection.select(alias_outgoing, EmailBridge, [])

    assert {:error, :connector_mismatch} =
             connection_event(alias_outgoing, :upsert_message).response
  end

  test "explicit BO connector failures never become virtual connections" do
    wrong = connector("discord")

    for provider <- [:web, "web"] do
      assert {:error, :channel_config_not_found} =
               connection_event(outgoing(provider, 2_000_000_000), :deliver_outgoing).response

      assert {:error, {:channel_not_configured, ^provider}} =
               connection_event(outgoing(provider, 2_000_000_000), :upsert_message).response

      for action <- [:deliver_outgoing, :upsert_message] do
        assert {:error, :connector_mismatch} =
                 connection_event(outgoing(provider, wrong.id), action).response
      end
    end

    refute_received {:origin_final, _, _}
    refute_received {:origin_upsert, _, _, _}
  end

  test "upsert wrapper returns origin config and details without outbound selection" do
    config = connector("discord")

    assert {:ok, origin, details} =
             Connection.for_upsert(with_file(outgoing(:discord, config.id)))

    assert origin.id == config.id
    assert details == Bridge.fetch_connection_details_for_config(config)
    refute Map.has_key?(details, :delivery_channel_id)
    refute Map.has_key?(details, :opts)
  end

  defp connection_event(outgoing, action, lookup \\ OriginLookup) do
    outgoing = %{outgoing | metadata: %{request_id: "status"}}
    event = Event.new(outgoing, :channels, opts: [bridge_module: lookup])
    Api.handle_event(event, action, nil)
  end

  defp assert_origin_callback(:deliver_outgoing, selected) do
    assert_received {:origin_final, _, details}
    assert details == Bridge.fetch_connection_details_for_config(selected)
  end

  defp assert_origin_callback(:upsert_message, selected) do
    assert_received {:origin_upsert, config, _, details}
    assert config.id == selected.id
    assert details == Bridge.fetch_connection_details_for_config(selected)
  end

  test "text retains exact selected details while files freeze settings, options and destination" do
    first = connector("mattermost")
    selected = connector("mattermost")
    outgoing = outgoing(:mattermost, selected.id)
    opts = [config: Zaq.Test.FileDeliveryAdapter]

    assert {:ok, details} = Connection.select(outgoing, JidoChatBridge, opts)
    assert details == Bridge.fetch_connection_details_for_config(selected)
    refute details == Bridge.fetch_connection_details_for_config(first)

    assert {:ok, frozen} = Connection.select(with_file(outgoing), JidoChatBridge, opts)
    assert frozen.id == selected.id
    assert frozen.settings == selected.settings
    assert frozen.opts == opts
    assert frozen.delivery_channel_id == "destination"
    assert Map.take(frozen, [:url, :token]) == details
  end

  test "provider default resolves the same connector for text and files" do
    config = connector("mattermost")
    outgoing = outgoing(:mattermost, nil)
    assert {:ok, details} = Connection.select(outgoing, JidoChatBridge, [])
    assert details == Bridge.fetch_connection_details_for_config(config)
    assert {:ok, %{id: id}} = Connection.select(with_file(outgoing), JidoChatBridge, [])
    assert id == config.id
  end

  test "missing provider configuration retains legacy text fallback but cannot authorize files" do
    outgoing = outgoing(:mattermost, nil)
    assert {:ok, %{}} = Connection.select(outgoing, JidoChatBridge, [])

    assert {:error, {:channel_not_configured, :mattermost}} =
             Connection.select(with_file(outgoing), JidoChatBridge, [])
  end

  property "malformed explicit connector IDs never select a default" do
    check all(id <- one_of([string(:alphanumeric), integer(-100..0)])) do
      for outgoing <- [outgoing(:mattermost, id), with_file(outgoing(:mattermost, id))] do
        assert {:error, :invalid_connector_id} = Connection.select(outgoing, JidoChatBridge, [])
      end
    end
  end

  test "missing, disabled, archived and wrong-provider explicit connectors never fall back" do
    connector("mattermost")
    disabled = connector("mattermost", %{enabled: false})
    {:ok, archived} = connector("mattermost") |> ChannelConfig.archive()
    wrong = connector("discord")

    for {id, reason} <- [
          {2_000_000_000, :channel_config_not_found},
          {disabled.id, :channel_disabled},
          {archived.id, :channel_archived},
          {wrong.id, :connector_mismatch}
        ],
        outgoing <- [outgoing(:mattermost, id), with_file(outgoing(:mattermost, id))] do
      assert {:error, ^reason} = Connection.select(outgoing, JidoChatBridge, [])
    end
  end

  test "BO virtual connections need no persisted configuration for text or planned files" do
    initial_count = Repo.aggregate(ChannelConfig, :count)

    for provider <- [:web, "web"] do
      outgoing = outgoing(provider, nil)
      assert {:ok, %{}} = Connection.select(outgoing, JidoChatBridge, [])

      assert {:ok, %{opts: [], delivery_channel_id: "destination"} = connection} =
               Connection.select(with_file(outgoing), JidoChatBridge, [])

      refute Map.has_key?(connection, :id)
      refute Map.has_key?(connection, :settings)
    end

    assert Repo.aggregate(ChannelConfig, :count) == initial_count
  end

  test "widget connectors retain exact persisted scope" do
    :ok = Zaq.System.set_global_base_url("https://zaq.example.test")
    selected = connector("web_widget")
    connector("web_widget")
    outgoing = outgoing(:web_widget, selected.id)
    assert {:ok, details} = Connection.select(outgoing, LegacyBridge, [])
    assert details == Bridge.fetch_connection_details_for_config(selected)
  end

  test "outbound selection errors remain errors" do
    config = connector("mattermost")

    assert {:error, :selected_outbound_unavailable} =
             Connection.select(with_file(outgoing(:mattermost, config.id)), RejectingBridge, [])
  end

  test "IMAP files freeze the selected SMTP transport while text retains origin details" do
    smtp =
      connector("email:smtp", %{
        settings: Map.put(smtp_settings(), "from_email", "selected@example.test")
      })

    connector("email:smtp")

    imap =
      connector("email:imap", %{
        settings: %{"imap" => %{"smtp_config_id" => smtp.id, "selected_mailboxes" => ["INBOX"]}}
      })

    outgoing = outgoing(:"email:imap", imap.id)

    assert {:ok, details} = Connection.select(outgoing, EmailBridge, [])
    assert details == Bridge.fetch_connection_details_for_config(imap)
    assert {:ok, frozen} = Connection.select(with_file(outgoing), EmailBridge, [])
    assert frozen.id == smtp.id
    assert frozen.settings == smtp.settings
    assert Map.take(frozen, [:url, :token]) == Bridge.fetch_connection_details_for_config(smtp)
    assert outgoing.routing_context.channel_config_id == imap.id
  end

  test "API legacy adapters retain selected text details even with unsupported attachments" do
    config = connector("mattermost")

    for outgoing <- [
          outgoing(:mattermost, config.id),
          with_file(outgoing(:mattermost, config.id))
        ] do
      event = Event.new(outgoing, :channels, opts: [bridge_module: LegacyLookup])

      assert %{response: {:ok, %{message_id: "legacy"}}} =
               Api.handle_event(event, :deliver_outgoing, nil)

      assert_received {:legacy_send, sent, details}
      assert sent.attachments == outgoing.attachments
      assert details == Bridge.fetch_connection_details_for_config(config)
      refute_received {:legacy_send, _, _}
    end
  end

  defp connector(provider, attrs \\ %{}) do
    %ChannelConfig{}
    |> ChannelConfig.changeset(
      with_mattermost_file_limit(
        Map.merge(
          %{
            name: "Connection #{System.unique_integer([:positive])}",
            provider: provider,
            kind: "retrieval",
            url: "https://#{System.unique_integer([:positive])}.example.test",
            token: "fixture-token",
            settings: if(provider == "email:smtp", do: smtp_settings(), else: %{})
          },
          attrs
        )
      )
    )
    |> Repo.insert!()
  end

  defp smtp_settings,
    do: %{
      "file_delivery" => %{
        "max_encoded_message_bytes" => 20_000,
        "max_attachments_per_message" => 2
      }
    }

  defp outgoing(provider, id),
    do: %Outgoing{
      provider: provider,
      channel_id: "destination",
      body: "answer",
      routing_context: %{channel_config_id: id}
    }

  defp with_file(outgoing),
    do: %{outgoing | attachments: [%Record{id: "file", kind: :file, content: "bytes"}]}
end
