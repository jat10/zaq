defmodule Zaq.Channels.Delivery.PreflightTest do
  use Zaq.DataCase, async: true
  use ExUnitProperties

  alias Zaq.Channels.{Api, Bridge, TransportRequirements}
  alias Zaq.Channels.Delivery.{Attachments, Connection}
  alias Zaq.ConnectorConfig.FileSettings
  alias Zaq.Contracts.Record
  alias Zaq.Engine.ChannelConfig
  alias Zaq.Engine.Messages.Outgoing
  alias Zaq.Event
  alias Zaq.Test.FileDeliveryAdapter

  defmodule SnapshotTransport do
    def capability_snapshot(connection), do: Keyword.fetch!(connection.opts, :fixture_snapshot)
    def execute_delivery_step(_, _, _), do: raise("preflight must not execute transport")
  end

  defmodule SnapshotLookup do
    def bridge_for(_), do: SnapshotTransport
    defdelegate fetch_connection_details_for_config(config), to: Bridge
  end

  setup do
    {:ok, settings} = FileSettings.normalize_form(%{"max_attachment_mb" => "0.33"})

    config =
      %ChannelConfig{}
      |> ChannelConfig.changeset(%{
        name: "Preflight #{Ecto.UUID.generate()}",
        provider: "mattermost",
        kind: "retrieval",
        url: "https://example.invalid",
        token: self() |> :erlang.pid_to_list() |> List.to_string(),
        settings: %{"file_delivery" => settings}
      })
      |> Repo.insert!()

    %{config: config}
  end

  test "0.33 MB boundaries share the final metadata planner without acquisition or sending",
       ctx do
    for size <- [329_999, 330_000, 330_001] do
      outgoing = outgoing(ctx.config, [file(size)])
      {:ok, connection} = Connection.select(outgoing, Zaq.Channels.JidoChatBridge, options())

      {:ok, snapshot} =
        Bridge.capability_snapshot_for_connection(Zaq.Channels.JidoChatBridge, connection)

      {:ok, requirements} = TransportRequirements.resolve(snapshot, connection)
      assert requirements.max_attachment_bytes == 330_000

      case Attachments.build_plan(outgoing, requirements) do
        {:ok, _} ->
          assert {:ok, %{status: :metadata_validated}} = preflight(outgoing)

        {:error, _} ->
          assert {:error,
                  %{
                    reason: :file_too_large,
                    record_id: "file",
                    filename: "file.pdf",
                    size_bytes: ^size,
                    limits: %{max_attachment_bytes: 330_000}
                  }} = preflight(outgoing)
      end
    end

    refute_received {:adapter_upload, _}
    refute_received {:adapter_send, _, _, _}
    refute_received {:adapter_fetch_media, _}
  end

  property "metadata preflight and final planning agree for arbitrary known sizes", ctx do
    check all(size <- integer(0..700_000), max_runs: 20) do
      result = preflight(outgoing(ctx.config, [file(size)]))
      assert match?({:ok, _}, result) == size <= 330_000
    end
  end

  test "unknown sizes defer byte validation and per-post counts can split", ctx do
    assert {:ok, _} =
             preflight(outgoing(ctx.config, Enum.map(1..25, &%{file(nil) | id: to_string(&1)})))

    refute_received {:adapter_upload, _}
    refute_received {:adapter_send, _, _, _}
  end

  test "BO virtual delivery retains the shared single-publication aggregate limit" do
    outgoing = %Outgoing{
      provider: :web,
      channel_id: "bo",
      body: "",
      attachments: Enum.map(1..128, &%{file(nil) | id: to_string(&1)})
    }

    assert {:ok, _} = preflight(outgoing)

    assert {:error, %{reason: :message_too_large, limits: %{max_attachments_per_message: 128}}} =
             preflight(%{
               outgoing
               | attachments: outgoing.attachments ++ [%{file(nil) | id: "129"}]
             })
  end

  test "configured values and declared ceilings share resolution and unavailable states stay distinct",
       ctx do
    outgoing = outgoing(ctx.config, [file(330_001)])
    snapshot = snapshot()
    opts = [bridge_module: SnapshotLookup, fixture_snapshot: {:ok, snapshot}]

    assert {:error, %{reason: :file_too_large, limits: %{max_attachment_bytes: 330_000}}} =
             preflight(outgoing, %{person: %{id: 1}}, opts)

    config =
      ctx.config
      |> ChannelConfig.changeset(%{
        settings: %{"file_delivery" => %{"max_attachment_bytes" => 1_000_000}}
      })
      |> Repo.update!()

    assert {:ok, _} = preflight(outgoing(config, [file(1_000_000)]), %{person: %{id: 1}}, opts)

    assert {:error, %{reason: :file_too_large, limits: %{max_attachment_bytes: 1_000_000}}} =
             preflight(outgoing(config, [file(1_000_001)]), %{person: %{id: 1}}, opts)

    failures = [
      {{:ok, put_in(snapshot, [:file_delivery, :limits, :max_attachment_bytes, :value], 200_000)},
       :invalid_configuration},
      {{:error, "private provider failure"}, :capabilities_unavailable},
      {{:ok, %{resolved: %{file: :native}}}, :capabilities_unavailable},
      {{:ok, %{resolved: %{file: false}}}, :unsupported},
      {{:ok, put_in(snapshot, [:file_delivery, :transfer_mode], :unresolved)},
       :unresolved_capabilities},
      {{:ok,
        put_in(
          snapshot,
          [:file_delivery, :limits, :max_attachments_per_message, :value],
          :unresolved
        )}, :invalid_configuration}
    ]

    for {snapshot, reason} <- failures do
      assert {:error, %{reason: ^reason} = facts} =
               preflight(outgoing, %{person: %{id: 1}},
                 bridge_module: SnapshotLookup,
                 fixture_snapshot: snapshot
               )

      refute inspect(facts) =~ "private provider failure"
    end
  end

  test "exact origin scope rejects another provider and malformed connector IDs", ctx do
    for {provider, id, reason} <- [
          {:discord, ctx.config.id, :connector_mismatch},
          {:mattermost, -1, :invalid_connector_id}
        ] do
      outgoing = %{
        outgoing(ctx.config, [file(1)])
        | provider: provider,
          routing_context: %{channel_config_id: id}
      }

      assert {:error, %{reason: ^reason}} = preflight(outgoing)
    end
  end

  test "no actor is rejected and failures never echo records, handles or credentials", ctx do
    outgoing =
      outgoing(ctx.config, [
        %{file(330_001) | materialization_handle: "secret-handle", raw: %{secret: "private"}}
      ])

    assert {:error, %{reason: :unauthorized}} = preflight(outgoing, nil)
    assert {:error, facts} = preflight(outgoing)
    refute inspect(facts) =~ "secret-handle"
    refute inspect(facts) =~ "private"
    refute inspect(facts) =~ ctx.config.token
  end

  defp file(size), do: %Record{id: "file", kind: :file, name: "file.pdf", size: size}

  defp outgoing(config, files),
    do: %Outgoing{
      body: "",
      channel_id: "room",
      provider: :mattermost,
      routing_context: %{channel_config_id: config.id},
      attachments: files
    }

  defp options, do: [config: FileDeliveryAdapter]

  defp preflight(outgoing, actor \\ %{person: %{id: 1}}, opts \\ options()) do
    event =
      Event.new(outgoing, :channels,
        actor: actor,
        opts: [action: :preflight_attachments, confidential: true] ++ opts
      )

    Api.handle_event(event, :preflight_attachments, nil).response
  end

  defp snapshot do
    %{
      resolved: %{file: :native},
      file_delivery: %{
        transfer_mode: :upload_then_publish,
        supports_attachment_edits: false,
        limits: %{
          max_attachment_bytes: %{value: 1_000_000, configurable: true, required: false},
          max_attachments_per_message: %{value: 2, configurable: true, required: false}
        }
      }
    }
  end
end
