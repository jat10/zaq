defmodule Zaq.Channels.Delivery.BridgeExecutionTest do
  use Zaq.DataCase, async: true
  import Zaq.ChannelDeliveryFixtures

  alias Zaq.Channels.{Api, Bridge, JidoChatBridge, WebBridge}
  alias Zaq.Channels.Delivery.{Executor, Plan}
  alias Zaq.Contracts.Record
  alias Zaq.Engine.ChannelConfig
  alias Zaq.Engine.Conversations.Message
  alias Zaq.Engine.Messages.Outgoing
  alias Zaq.Event
  alias Zaq.Test.{FileDeliveryAdapter, TextDeliveryAdapter}

  defmodule ObservedBridge do
    defdelegate capability_snapshot(config), to: JidoChatBridge
    defdelegate prepare_upload_request(files, connection), to: JidoChatBridge
    defdelegate prepare_delivery_message(outgoing, files, connection), to: JidoChatBridge

    def send_reply(outgoing, connection),
      do:
        JidoChatBridge.send_reply(
          outgoing,
          Map.put(connection, :opts, config: FileDeliveryAdapter)
        )

    def execute_delivery(outgoing, plan, connection, opts) do
      send(self(), {:bridge_entry, outgoing, plan, connection, opts})
      Executor.execute(outgoing, plan, __MODULE__, connection, opts)
    end

    def execute_delivery_step(step, inputs, connection) do
      connection.token
      |> String.to_charlist()
      |> :erlang.list_to_pid()
      |> send({:bridge_step, step.operation, connection.id})

      JidoChatBridge.execute_delivery_step(step, inputs, connection)
    end

    def complete_delivery(outgoing, result) do
      send(self(), {:bridge_complete, result})
      JidoChatBridge.complete_delivery(outgoing, result)
    end
  end

  defmodule DefaultBridge do
    @behaviour Zaq.Channels.CommunicationBridge
    use Zaq.Channels.CommunicationBridge
    defdelegate send_reply(outgoing, connection), to: ObservedBridge
    defdelegate capability_snapshot(config), to: ObservedBridge
    defdelegate prepare_upload_request(files, connection), to: ObservedBridge
    defdelegate prepare_delivery_message(outgoing, files, connection), to: ObservedBridge
    defdelegate execute_delivery_step(step, inputs, connection), to: ObservedBridge
  end

  defmodule LegacyStepBridge do
    defdelegate capability_snapshot(config), to: ObservedBridge
    defdelegate prepare_upload_request(files, connection), to: ObservedBridge
    defdelegate prepare_delivery_message(outgoing, files, connection), to: ObservedBridge
    defdelegate execute_delivery_step(step, inputs, connection), to: ObservedBridge
  end

  defmodule EntryOnlyBridge do
    @behaviour Zaq.Channels.CommunicationBridge
    use Zaq.Channels.CommunicationBridge
    @impl true
    def execute_delivery(_, _, _, _), do: raise("entry cannot grant transport support")

    @impl true
    def send_reply(_, connection) do
      send(self(), {:legacy_text, connection})
      {:ok, %{message_id: "legacy"}}
    end
  end

  defmodule Lookup do
    def bridge_for(_), do: ObservedBridge
    defdelegate fetch_channel_config(provider), to: Bridge
    defdelegate fetch_connection_details(provider), to: Bridge
    defdelegate fetch_connection_details_for_config(config), to: Bridge
  end

  defmodule DefaultLookup do
    def bridge_for(_), do: DefaultBridge
    defdelegate fetch_connection_details_for_config(config), to: Bridge
  end

  defmodule LegacyLookup do
    def bridge_for(_), do: LegacyStepBridge
    defdelegate fetch_connection_details_for_config(config), to: Bridge
  end

  defmodule EntryOnlyLookup do
    def bridge_for(_), do: EntryOnlyBridge
    defdelegate fetch_connection_details_for_config(config), to: Bridge
  end

  setup do
    Code.ensure_loaded!(FileDeliveryAdapter)
    Code.ensure_loaded!(TextDeliveryAdapter)
    ctx = stored_channel_answer()

    config =
      ctx.config
      |> ChannelConfig.changeset(%{token: self() |> :erlang.pid_to_list() |> List.to_string()})
      |> Repo.update!()

    %{ctx | config: config}
  end

  test "API hands one separate plan and frozen connection to the bridge before shared steps",
       ctx do
    outgoing = outgoing(ctx)
    assert %{response: {:ok, %{message_id: id}}} = deliver(outgoing)
    assert_received {:bridge_entry, sent, %Plan{} = plan, connection, opts}
    assert :ok = Plan.validate(plan, 1)
    refute Map.has_key?(sent, :plan)
    refute Map.has_key?(sent.metadata, :plan)
    assert connection.id == ctx.config.id
    assert connection.settings == ctx.config.settings
    assert opts[:context].actor == %{id: "owner"}
    assert connection.opts[:config] == FileDeliveryAdapter
    assert_received {:bridge_step, :upload, connector_id}
    assert connector_id == ctx.config.id
    assert_received {:bridge_step, :send, ^connector_id}
    assert_received {:bridge_complete, result}
    assert length(result.steps) == 2
    refute_received {:bridge_entry, _, _, _, _}
    refute_received {:bridge_complete, _}
    assert Repo.get!(Message, ctx.answer.id).external_message_id == id
    assert_received {:adapter_upload, _}
    assert_received {:adapter_send, "room", _, _}
    refute_received {:adapter_upload, _}
    refute_received {:adapter_send, _, _, _}
  end

  test "requirements-error fallback enters the same bridge without acquiring or uploading", ctx do
    assert %{response: {:ok, _}} = deliver(outgoing(ctx), fixture_adapter: TextDeliveryAdapter)
    assert_received {:bridge_entry, _, {:error, _}, _, _}
    assert_received {:bridge_step, :send, _}
    assert_received {:bridge_complete, _}
    refute_received {:adapter_upload, _}
    refute_received {:bridge_entry, _, _, _, _}
  end

  test "ordinary text retains send_reply without entering plan execution", ctx do
    assert %{response: {:ok, _}} = deliver(%{outgoing(ctx) | attachments: []})
    assert_received {:adapter_send, "room", _, _}
    refute_received {:bridge_entry, _, _, _, _}
    refute_received {:bridge_step, _, _}
    refute_received {:bridge_complete, _}
  end

  test "default communication entry pins its own bridge for shared execution", ctx do
    assert function_exported?(DefaultBridge, :execute_delivery, 4)
    assert %{response: {:ok, _}} = deliver(outgoing(ctx), bridge_module: DefaultLookup)
    assert_received {:bridge_step, :upload, id}
    assert id == ctx.config.id
    assert_received {:bridge_step, :send, ^id}
    refute_received {:bridge_entry, _, _, _, _}
  end

  test "legacy step-only bridges retain the shared executor compatibility path", ctx do
    refute function_exported?(LegacyStepBridge, :execute_delivery, 4)
    assert %{response: {:ok, _}} = deliver(outgoing(ctx), bridge_module: LegacyLookup)
    assert_received {:bridge_step, :upload, _}
    assert_received {:bridge_step, :send, _}
    assert_received {:adapter_upload, _}
    refute_received {:adapter_upload, _}
    refute_received {:bridge_entry, _, _, _, _}
  end

  test "a plan entry alone cannot activate attachment execution", ctx do
    assert %{response: {:ok, %{message_id: "legacy"}}} =
             deliver(outgoing(ctx), bridge_module: EntryOnlyLookup)

    assert_received {:legacy_text, connection}
    assert connection == Bridge.fetch_connection_details_for_config(ctx.config)
    refute_received {:adapter_upload, _}
  end

  test "built-in entries expose the same contract without enabling PR5 web file support" do
    for bridge <- [JidoChatBridge, Zaq.Channels.EmailBridge, WebBridge] do
      Code.ensure_loaded!(bridge)
      assert function_exported?(bridge, :execute_delivery, 4)
    end

    refute function_exported?(WebBridge, :execute_delivery_step, 3)
  end

  defp deliver(outgoing, opts \\ []) do
    event =
      Event.new(outgoing, :channels,
        actor: %{id: "owner"},
        opts: Keyword.merge([bridge_module: Lookup, config: FileDeliveryAdapter], opts)
      )

    Api.handle_event(event, :deliver_outgoing, nil)
  end

  defp outgoing(ctx),
    do: %Outgoing{
      provider: :mattermost,
      channel_id: "room",
      body: ctx.answer.content,
      routing_context: %{channel_config_id: ctx.config.id, conversation_type: :room},
      metadata: %{
        user_message_id: ctx.input.id,
        assistant_message_id: ctx.answer.id,
        persisted_assistant_message_id: ctx.answer.id
      },
      attachments: [%Record{id: "file", kind: :file, content: "file bytes", name: "file.dat"}]
    }
end
