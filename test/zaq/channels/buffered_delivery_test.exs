defmodule Zaq.Channels.BufferedDeliveryTest do
  use Zaq.DataCase, async: false

  alias Zaq.Accounts.People
  alias Zaq.Contracts.Record
  alias Zaq.Engine.ChannelConfig

  defmodule BufferedBridge do
    def get_file(_config, params, _context) do
      send(params.observer, :source_metadata_read)

      {:ok,
       %{
         record: %Record{
           id: "source",
           kind: :file,
           name: "source.bin",
           permissions: [
             %Record{
               id: "permission",
               kind: :permission,
               attributes: %{
                 "principal" => %{"channel" => "email", "identifier" => "allowed@example.com"},
                 "access_rights" => ["read"]
               }
             }
           ]
         }
       }}
    end

    def download_document(_config, params, _context) do
      send(Map.get(params, :observer, self()), :buffered_download)

      {:ok,
       %{
         record: %Record{
           id: "source",
           kind: :file,
           name: "source.bin",
           mime_type: "application/octet-stream",
           content: Base.encode64(<<0, 255, 200>>),
           attributes: %{"encoding" => "base64"}
         }
       }}
    end

    def stream_document(_config, params, _context, _sink) do
      send(params.observer, :unexpected_incremental_attempt)
      raise "no incremental capability advertised"
    end
  end

  defmodule ExplicitBufferedBridge do
    defdelegate get_file(config, params, context), to: BufferedBridge
    defdelegate download_document(config, params, context), to: BufferedBridge
    defdelegate stream_document(config, params, context, sink), to: BufferedBridge
    def streaming_acquisition?(_config, _params), do: false
  end

  defmodule BufferedConfig do
    def get(:zaq, :channels, _default), do: %{google_drive: %{bridge: BufferedBridge}}
    def get(app, key, default), do: Application.get_env(app, key, default)
  end

  defmodule ExplicitBufferedConfig do
    def get(:zaq, :channels, _default), do: %{google_drive: %{bridge: ExplicitBufferedBridge}}
    def get(app, key, default), do: Application.get_env(app, key, default)
  end

  setup do
    config =
      %ChannelConfig{}
      |> ChannelConfig.changeset(%{
        name: "buffered-#{Ecto.UUID.generate()}",
        provider: "google_drive",
        kind: "data_source",
        enabled: true
      })
      |> Repo.insert!()

    {:ok, allowed} =
      People.create_person(%{"full_name" => "Allowed", "email" => "allowed@example.com"})

    {:ok, denied} =
      People.create_person(%{"full_name" => "Denied", "email" => "denied@example.com"})

    %{config: config, allowed: allowed, denied: denied, tasks: start_supervised!(Task.Supervisor)}
  end

  test "absent and explicit false capabilities use authorized buffered acquisition exactly once",
       ctx do
    for config <- [BufferedConfig, ExplicitBufferedConfig] do
      {job, key} = download(ctx, ctx.allowed, config)
      assert_receive :source_metadata_read, 2_000
      assert_receive :buffered_download, 2_000

      assert_receive {:web_attachment_stream, ^key, "response.attachment.metadata",
                      %{source: source}},
                     2_000

      refute_receive {:web_attachment_stream, ^key, "response.attachment.chunk", _}, 30
      send(source, {:web_attachment_ack, key, self()})

      assert_receive {:web_attachment_stream, ^key, "response.attachment.chunk",
                      %{value: <<0, 255, 200>>}},
                     2_000

      send(source, {:web_attachment_ack, key, self()})
      assert {:ok, %{delivered: true}} = Task.await(job)
      refute_received :buffered_download
      refute_received :unexpected_incremental_attempt
    end
  end

  test "a denied current grant cannot start buffered or incremental acquisition", ctx do
    {job, key} = download(ctx, ctx.denied, ExplicitBufferedConfig)
    assert_receive :source_metadata_read, 2_000
    assert {:error, :unauthorized} = Task.await(job)
    refute_received :buffered_download
    refute_received :unexpected_incremental_attempt
    refute_received {:web_attachment_stream, ^key, "response.attachment.metadata", _}
  end

  test "ordinary materialize retains the encoded Record through the same config seam", ctx do
    {:ok, handle} =
      Zaq.Materialization.issue("data_source_document", %{
        "provider" => "google_drive",
        "file_id" => "source",
        "config_id" => to_string(ctx.config.id)
      })

    assert {:ok, %{record: %Record{} = record}} =
             Zaq.Materialization.materialize(
               handle,
               %{actor: %{person: %{id: ctx.allowed.id}}, config: BufferedConfig}
             )

    assert record.content == Base.encode64(<<0, 255, 200>>)
    assert record.attributes["encoding"] == "base64"
  end

  defp download(ctx, person, config) do
    params = %{"file_id" => "source", config_id: ctx.config.id, observer: self()}
    sink = %{owner: self(), reference: make_ref()}

    job =
      Task.Supervisor.async_nolink(ctx.tasks, fn ->
        event =
          Zaq.Event.new(
            %{
              provider: :google_drive,
              params: params,
              delivery: %{prefer_stream: true, sink: sink}
            },
            :channels,
            actor: %{person: %{id: person.id}},
            opts: [action: :data_source_download_document, confidential: true, config: config]
          )

        Zaq.NodeRouter.dispatch(event).response
      end)

    {job, sink.reference}
  end
end
