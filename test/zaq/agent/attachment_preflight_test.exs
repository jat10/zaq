defmodule Zaq.Agent.AttachmentPreflightTest do
  use Zaq.DataCase, async: true

  alias Zaq.Accounts.Person
  alias Zaq.Agent.Tools.ActionContract
  alias Zaq.Agent.Tools.DataSource.AttachDocuments
  alias Zaq.Channels.Delivery.Preparation
  alias Zaq.Channels.TransportRequirements
  alias Zaq.Contracts.Record
  alias Zaq.Contracts.Record.Provenance
  alias Zaq.Engine.ChannelConfig
  alias Zaq.Engine.Messages.Incoming
  alias Zaq.Test.FileDeliveryAdapter

  setup do
    config =
      %ChannelConfig{}
      |> ChannelConfig.changeset(%{
        name: "Tool preflight #{Ecto.UUID.generate()}",
        provider: "mattermost",
        kind: "retrieval",
        url: "https://example.invalid",
        token: self() |> :erlang.pid_to_list() |> List.to_string(),
        settings: %{"file_delivery" => %{"max_attachment_bytes" => 330_000}}
      })
      |> Repo.insert!()

    %{config: config}
  end

  test "mixed oversize batch fails atomically and a valid retry succeeds", ctx do
    context = context(ctx.config)
    a = file("a", 1)
    assert {:ok, instruction} = choose(context, "replace", [a])
    assert {:ok, [^a]} = AttachDocuments.reduce_selection([], instruction)

    assert {:error,
            %{
              details: %{
                reason: :file_too_large,
                record_id: "b",
                size_bytes: 330_001,
                limits: %{max_attachment_bytes: 330_000}
              }
            }} = choose(context, "add", [file("c", 1), file("b", 330_001)])

    assert {:ok, instruction} = choose(context, "add", [file("c", 1)])
    assert {:ok, selected} = AttachDocuments.reduce_selection([a], instruction)
    assert Enum.map(selected, & &1.id) == ["a", "c"]
    refute_received {:adapter_upload, _}
    refute_received {:adapter_send, _, _, _}
  end

  test "cleanup ignores unavailable destinations", ctx do
    context = put_in(context(ctx.config).incoming.provider, :unknown_destination)
    assert {:ok, _} = choose(context, "remove", [file("a", 1)])
    assert {:ok, _} = choose(context, "replace", [])
  end

  test "unknown and native-export metadata is provisional; acquired bytes are checked", ctx do
    for record <- [
          file("unknown", nil),
          %{file("native", 999_999_999) | mime_type: "application/vnd.google-apps.document"}
        ] do
      assert {:ok, _} = choose(context(ctx.config), "replace", [record])
    end

    requirements = %TransportRequirements{
      transfer_mode: :send_with_attachments,
      max_attachments_per_message: 2,
      max_attachment_bytes: 330_000
    }

    assert {:error, :file_too_large} =
             Preparation.acquire(
               %{file("actual", nil) | content: String.duplicate("x", 330_001)},
               requirements
             )
  end

  test "trusted actor and authenticity remain mandatory with a destination", ctx do
    context = context(ctx.config)

    assert {:error, %{details: %{reason: :unauthorized}}} =
             choose(%{context | actor: nil}, "add", [file("a", 1)])

    assert {:error, %Jido.Action.Error.InvalidInputError{}} =
             choose(context, "add", [%{file("a", 1) | id: "tampered"}])
  end

  test "destinationless pending calls deliberately retain authorization-only selection", ctx do
    context = context(ctx.config) |> Map.delete(:incoming)

    for provider <- [nil, ""] do
      assert {:ok, %{records: [_]}} =
               choose(
                 Map.put(context, :incoming, %Incoming{
                   provider: provider,
                   channel_id: "workflow",
                   content: "Select"
                 }),
                 "add",
                 [file("workflow", 999_999_999)]
               )
    end

    assert {:ok, _} = choose(context, "add", [file("workflow", 999_999_999)])
    refute_received :adapter_requirements
  end

  defp context(config),
    do: %{
      actor: %Person{id: 1, email: "reader@example.com", channels: []},
      config: FileDeliveryAdapter,
      request_id: "request",
      state: %{requests: %{"request" => %{status: :pending}}},
      incoming: %Incoming{
        provider: :mattermost,
        channel_id: "room",
        content: "Select",
        routing_context: %{channel_config_id: config.id}
      }
    }

  defp file(id, size) do
    permission = %Record{
      id: "read",
      kind: :permission,
      attributes: %{
        "principal_type" => "email",
        "principal_key" => "reader@example.com",
        "access_rights" => ["read"]
      }
    }

    {:ok, record} =
      Provenance.seal(%Record{
        id: id,
        kind: :file,
        name: "#{id}.pdf",
        size: size,
        permissions: [permission]
      })

    record
  end

  defp choose(context, operation, records),
    do:
      ActionContract.execute(AttachDocuments, %{operation: operation, records: records}, context)
end
