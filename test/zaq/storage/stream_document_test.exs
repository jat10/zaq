defmodule Zaq.Storage.StreamDocumentTest do
  use Zaq.DataCase, async: true

  alias Zaq.Materialization
  alias Zaq.Storage
  alias Zaq.Storage.{EntryCatalog, VolumeConfig}
  alias Zaq.Storage.Materializers.DiskDocument
  alias Zaq.TestSupport.DiskConfigFixture

  setup do
    disk = DiskConfigFixture.get_or_create!()
    {:ok, opts} = VolumeConfig.opts_for_channel_config(disk)
    volume = opts |> Keyword.fetch!(:storage_config) |> Keyword.fetch!(:default_volume)
    path = "stream-source-#{Ecto.UUID.generate()}/binary.dat"
    {:ok, full_path} = Storage.resolve_path(volume, path, opts)
    File.mkdir_p!(Path.dirname(full_path))
    bytes = :binary.copy(<<0, 255, 10, 200>>, 50_000)
    File.write!(full_path, bytes)
    {:ok, entry} = EntryCatalog.ensure(volume, path, "file")
    on_exit(fn -> File.rm_rf!(Path.dirname(full_path)) end)
    %{disk: disk, entry: entry, bytes: bytes, tasks: start_supervised!(Task.Supervisor)}
  end

  test "signed disk materialization streams through the actual Storage boundary", ctx do
    owner = self()
    reference = make_ref()
    sink = %{owner: owner, reference: reference}
    {:ok, handle} = DiskDocument.issue(ctx.entry.id, %{"config_id" => to_string(ctx.disk.id)})

    task =
      Task.Supervisor.async_nolink(ctx.tasks, fn ->
        Materialization.materialize(handle, %{skip_permissions: true}, "File unavailable", %{}, %{
          prefer_stream: true,
          sink: sink
        })
      end)

    assert_receive {:web_attachment_stream, ^reference, "response.attachment.started", _}

    assert_receive {:web_attachment_stream, ^reference, "response.attachment.metadata",
                    %{source: source, value: metadata}}

    assert metadata.size == byte_size(ctx.bytes)
    assert metadata.filename == "binary.dat"
    refute_receive {:web_attachment_stream, ^reference, "response.attachment.chunk", _}, 30
    send(source, {:web_attachment_ack, reference, owner})
    assert receive_bytes(reference, byte_size(ctx.bytes), []) == ctx.bytes
    assert {:ok, %{delivered: true}} = Task.await(task)
  end

  test "missing source authority cannot begin streaming", ctx do
    sink = %{owner: self(), reference: make_ref()}
    {:ok, handle} = DiskDocument.issue(ctx.entry.id, %{"config_id" => to_string(ctx.disk.id)})

    assert {:error, "File unavailable: :unauthorized"} =
             Materialization.materialize(handle, %{}, "File unavailable", %{}, %{
               prefer_stream: true,
               sink: sink
             })

    reference = sink.reference
    refute_received {:web_attachment_stream, ^reference, "response.attachment.metadata", _}
    refute_received {:web_attachment_stream, ^reference, "response.attachment.chunk", _}
  end

  defp receive_bytes(_reference, 0, chunks), do: chunks |> Enum.reverse() |> IO.iodata_to_binary()

  defp receive_bytes(reference, remaining, chunks) do
    assert_receive {:web_attachment_stream, ^reference, "response.attachment.chunk",
                    %{source: source, value: bytes}}

    assert byte_size(bytes) <= 65_536
    send(source, {:web_attachment_ack, reference, self()})
    receive_bytes(reference, remaining - byte_size(bytes), [bytes | chunks])
  end
end
