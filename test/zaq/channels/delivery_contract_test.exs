defmodule Zaq.Channels.DeliveryContractTest do
  use ExUnit.Case, async: true

  alias Zaq.Channels.{Api, EmailBridge, JidoChatBridge, TransportRequirements, WebBridge}
  alias Zaq.Channels.Web.{Delivery, Response}
  alias Zaq.Contracts.Record
  alias Zaq.Engine.Messages.{Incoming, Outgoing}
  alias Zaq.Engine.Messages.Incoming.RoutingContext
  alias Zaq.Event

  test "the Channel entrypoint retains text-only delivery without echoing incoming files" do
    topic = "chat:pr4-#{System.unique_integer([:positive])}"
    Phoenix.PubSub.subscribe(Zaq.PubSub, topic)
    records = [%Record{id: "lazy", kind: :file, materialization_handle: "cannot-be-redeemed"}]

    incoming = %Incoming{
      content: "question",
      provider: :web,
      channel_id: "session",
      attachments: records,
      routing_context: %RoutingContext{
        attributes: %{"web_delivery" => topic |> Delivery.bo() |> Delivery.reference()}
      }
    }

    outgoing =
      Outgoing.from_pipeline_result(incoming, %{
        answer: "answer",
        request_id: "request"
      })

    event = Event.new(outgoing, :channels, opts: [action: :deliver_outgoing])

    assert %{response: {:ok, %{delivered: true}}} =
             Api.handle_event(event, :deliver_outgoing, nil)

    assert_receive {:web_response, :pipeline_result,
                    %Response{type: :message_complete, payload: payload}}

    assert payload.body == "answer"
    refute Map.has_key?(payload, :attachments)
    refute Map.has_key?(payload, :plan)
    assert outgoing.attachments == []
    assert incoming.attachments == records
  end

  test "explicit outgoing files are processed instead of silently ignored" do
    topic = "chat:files-#{System.unique_integer([:positive])}"
    Phoenix.PubSub.subscribe(Zaq.PubSub, topic)
    records = [%Record{id: "lazy", kind: :file, materialization_handle: "cannot-be-redeemed"}]

    outgoing = %Outgoing{
      provider: :web,
      channel_id: "session",
      body: "answer",
      attachments: records,
      routing_context: %RoutingContext{
        attributes: %{"web_delivery" => topic |> Delivery.bo() |> Delivery.reference()}
      }
    }

    event = Event.new(outgoing, :channels, opts: [action: :deliver_outgoing])

    assert %{response: {:error, %{outcome: :unconfirmed}}} =
             Api.handle_event(event, :deliver_outgoing, nil)

    refute_received {:web_response, _, _}
    assert outgoing.attachments == records
  end

  test "selected Jido adapters expose only declared file requirements" do
    connection = %{id: 42, provider: :mattermost, settings: %{}}
    assert {:ok, snapshot} = JidoChatBridge.capability_snapshot(connection)
    assert snapshot.resolved.file == :native
    assert snapshot.file_delivery.limits.max_attachment_bytes.required

    assert {:error, {:invalid_configuration, %{"max_attachment_bytes" => _}}} =
             TransportRequirements.resolve(snapshot, connection)

    for provider <- [:telegram, :discord] do
      connection = %{id: 42, provider: provider, settings: %{}}
      assert {:ok, snapshot} = JidoChatBridge.capability_snapshot(connection)
      assert snapshot.resolved.file in [:native, :fallback]
      refute Map.has_key?(snapshot, :file_delivery)

      assert {:error, :capabilities_unavailable} =
               TransportRequirements.resolve(snapshot, connection)
    end
  end

  test "SMTP requires explicit limits, IMAP rejects files and web uses source references" do
    smtp = %{id: 42, provider: "email:smtp", settings: %{}}
    assert {:ok, snapshot} = EmailBridge.capability_snapshot(smtp)
    assert {:error, {:invalid_configuration, _}} = TransportRequirements.resolve(snapshot, smtp)

    configured =
      put_in(smtp.settings["file_delivery"], %{
        "max_attachments_per_message" => 2,
        "max_encoded_message_bytes" => 20_000
      })

    assert {:ok, %{transfer_mode: :send_with_attachments}} =
             TransportRequirements.resolve(snapshot, configured)

    assert {:ok, snapshot} =
             EmailBridge.capability_snapshot(%{id: 42, provider: "email:imap", settings: %{}})

    assert {:error, :unsupported} =
             TransportRequirements.resolve(snapshot, %{provider: "email:imap", settings: %{}})

    for provider <- [:web, :web_widget] do
      connection = %{id: 42, provider: provider, settings: %{}}
      assert {:ok, snapshot} = WebBridge.capability_snapshot(connection)

      assert {:ok, %{transfer_mode: :source_references, max_attachments_per_message: 128}} =
               TransportRequirements.resolve(snapshot, connection)
    end
  end
end
