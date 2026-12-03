defmodule Zaq.Materialization.ContentDeliveryTest do
  use ExUnit.Case, async: true
  use ExUnitProperties

  alias Zaq.Contracts.Record
  alias Zaq.Materialization
  alias Zaq.Materialization.Stream

  defmodule BufferedHandler do
    def do_materialize(_locator, _context, _options), do: {:ok, %{content: "ordinary"}}
  end

  defmodule SourceRouter do
    def dispatch(event) do
      id = event.request.params["file_id"]
      send(event.request.delivery.sink.owner, {:source_options, id, event.request.params})

      result =
        Materialization.acquire_and_deliver(event.request.delivery, %{}, fn ->
          {:ok, %{record: Map.fetch!(Process.get(:source_records), id)}}
        end)

      %{event | response: result}
    end
  end

  setup do
    %{tasks: start_supervised!(Task.Supervisor)}
  end

  test "a buffered-only routing handler retains ordinary calls and rejects unsupported delivery" do
    assert {:ok, %{content: "ordinary"}} =
             Materialization.materialize_with_handler(BufferedHandler, %{}, %{}, %{})

    delivery = %{prefer_stream: true, sink: %{owner: self(), reference: make_ref()}}

    assert {:error, :materialization_delivery_unsupported} =
             Materialization.materialize_with_handler(BufferedHandler, %{}, %{}, %{}, delivery)
  end

  property "source-local buffered binary and base64 deliver exact bounded chunks", ctx do
    check all(
            bytes <- binary(max_length: 150_000),
            encoding <- member_of(["binary", "base64"]),
            max_runs: 20
          ) do
      content = if encoding == "base64", do: Base.encode64(bytes), else: bytes

      record = %Record{
        id: "source",
        kind: :file,
        name: "source.bin",
        mime_type: "application/octet-stream",
        content: content,
        attributes: %{"encoding" => encoding}
      }

      {job, key} = start_delivery(ctx, fn -> {:ok, %{record: record}} end)
      assert {metadata, ^bytes} = collect(job, key)
      assert metadata.filename == "source.bin"
    end
  end

  test "large and empty fallback retain metadata and return no body", ctx do
    for bytes <- [<<>>, :binary.copy(<<0, 255, 200>>, 70_000)] do
      record = %Record{
        id: "source",
        kind: :file,
        content: bytes,
        name: "source",
        mime_type: "application/pdf"
      }

      {job, key} = start_delivery(ctx, fn -> {:ok, %{record: record}} end)
      assert {%{content_type: "application/pdf"}, ^bytes} = collect(job, key)
    end
  end

  test "only an acquired zero-size file without a lazy handle attests an absent empty body",
       ctx do
    record = %Record{id: "empty", kind: :file, size: 0, content: nil}
    {job, key} = start_delivery(ctx, fn -> {:ok, %{record: record}} end)
    assert {_metadata, ""} = collect(job, key)

    assert {:error, :invalid_materialized_content} =
             Materialization.content_bytes(%{record | size: nil})

    assert {:error, :invalid_materialized_content} =
             Materialization.content_bytes(%{record | kind: :message})
  end

  test "an incremental failure never invokes buffered acquisition", ctx do
    owner = self()

    incremental = fn sink ->
      :ok = Materialization.deliver_metadata(sink, %{filename: "source"})
      :ok = Stream.chunk(sink, "prefix")
      {:error, :controlled_failure}
    end

    {job, key} =
      start_delivery(
        ctx,
        fn ->
          send(owner, :buffered_attempt)
          {:ok, %{content: "wrong"}}
        end,
        incremental
      )

    assert_receive {:web_attachment_stream, ^key, "response.attachment.metadata",
                    %{source: source}},
                   2_000

    send(source, {:web_attachment_ack, key, self()})

    assert_receive {:web_attachment_stream, ^key, "response.attachment.chunk",
                    %{value: "prefix"}},
                   2_000

    send(source, {:web_attachment_ack, key, self()})
    assert {:error, :controlled_failure} = Task.await(job)
    refute_received :buffered_attempt
    refute_received {:web_attachment_stream, ^key, "response.attachment.chunk", _}
  end

  test "invalid delivery and content fail before metadata without exposing payloads", ctx do
    for delivery <- [
          nil,
          %{},
          %{
            prefer_stream: true,
            sink: %{owner: self(), reference: make_ref()},
            metadata: "secret"
          },
          %{
            prefer_stream: true,
            sink: %{owner: self(), reference: make_ref()},
            inherited_metadata: nil
          }
        ] do
      assert {:error, :invalid_materialization_delivery} =
               Materialization.acquire_and_deliver(delivery, %{}, fn ->
                 flunk("must not acquire")
               end)
    end

    for record <- [
          %Record{
            id: "content",
            kind: :file,
            content: "secret",
            attributes: %{"encoding" => "unsupported"}
          },
          %Record{
            id: "content",
            kind: :file,
            content: "secret!",
            attributes: %{"encoding" => "base64"}
          },
          %Record{id: "content", kind: :file, content: %{secret: "payload"}}
        ] do
      {job, key} = start_delivery(ctx, fn -> {:ok, %{record: record}} end)
      assert {:error, :invalid_materialized_content} = Task.await(job)
      refute_received {:web_attachment_stream, ^key, "response.attachment.metadata", _}
    end
  end

  test "an incremental callback cannot claim arbitrary lazy success", ctx do
    {job, _key} =
      start_delivery(ctx, fn -> flunk("no buffered retry") end, fn _ ->
        {:ok, %{record: %Record{id: "content", kind: :file, content: nil}}}
      end)

    assert {:error, :materialization_acquisition_failed} = Task.await(job)
  end

  test "cancellation interrupts a blocked buffered acquisition", ctx do
    owner = self()

    {job, key} =
      start_delivery(ctx, fn ->
        send(owner, {:blocked_source, self()})

        receive do
          :continue -> {:ok, %{content: "too late"}}
        end
      end)

    assert_receive {:web_attachment_stream, ^key, "response.attachment.started", %{guard: guard}},
                   2_000

    assert_receive {:blocked_source, source}, 2_000
    send(guard, {:web_attachment_cancel, key, self()})
    assert_receive {:DOWN, ref, :process, ^source, :killed}, 2_000
    assert ref == job.ref
    refute_received {:web_attachment_stream, ^key, "response.attachment.metadata", _}
  end

  test "nested lazy handles retain outer filename and actual export MIME even when empty", ctx do
    {:ok, outer} = handle("outer")
    {:ok, nested} = handle("nested")

    for bytes <- ["exported", ""] do
      records = %{
        "outer" => %Record{
          id: "outer",
          kind: :file,
          name: "Original title",
          size: 0,
          mime_type: "application/vnd.google-apps.document",
          materialization_handle: nested
        },
        "nested" => %Record{
          id: "nested",
          kind: :file,
          name: "child.pdf",
          mime_type: "application/pdf",
          content: bytes
        }
      }

      {job, key} = start_materialization(ctx, outer, records)

      assert {%{filename: "Original title", content_type: "application/pdf"} = metadata, ^bytes} =
               collect(job, key)

      refute Map.has_key?(metadata, :size)

      assert_receive {:source_options, "outer", %{"export_mime_type" => "application/pdf"}}
      assert_receive {:source_options, "nested", params}
      refute Map.has_key?(params, "export_mime_type")
    end
  end

  test "lazy source cycles preserve the existing depth limit", ctx do
    {:ok, cyclic} = handle("cycle")
    records = %{"cycle" => %Record{id: "cycle", kind: :file, materialization_handle: cyclic}}
    {job, key} = start_materialization(ctx, cyclic, records)
    assert {:error, "File unavailable: materialization depth exceeded"} = Task.await(job)
    assert_receive {:source_options, "cycle", _}
    assert_receive {:source_options, "cycle", _}
    assert_receive {:source_options, "cycle", _}
    refute_received {:source_options, "cycle", _}
    refute_received {:web_attachment_stream, ^key, "response.attachment.metadata", _}
  end

  defp handle(id),
    do:
      Materialization.issue("data_source_document", %{
        "provider" => "google_drive",
        "file_id" => id
      })

  defp start_materialization(ctx, handle, records) do
    delivery = %{prefer_stream: true, sink: %{owner: self(), reference: make_ref()}}

    job =
      Task.Supervisor.async_nolink(ctx.tasks, fn ->
        Process.put(:source_records, records)

        Materialization.materialize(
          handle,
          %{node_router: SourceRouter},
          "File unavailable",
          %{"export_mime_type" => "application/pdf"},
          delivery
        )
      end)

    {job, delivery.sink.reference}
  end

  defp start_delivery(ctx, acquire, incremental \\ nil) do
    sink = %{owner: self(), reference: make_ref()}

    job =
      Task.Supervisor.async_nolink(ctx.tasks, fn ->
        Materialization.acquire_and_deliver(
          %{prefer_stream: true, sink: sink},
          %{},
          acquire,
          incremental
        )
      end)

    {job, sink.reference}
  end

  defp collect(job, key) do
    assert_receive {:web_attachment_stream, ^key, "response.attachment.metadata",
                    %{source: source, value: metadata}},
                   2_000

    refute_receive {:web_attachment_stream, ^key, "response.attachment.chunk", _}, 10
    send(source, {:web_attachment_ack, key, self()})
    {metadata, collect_chunks(job, key, [])}
  end

  defp collect_chunks(job, key, chunks) do
    receive do
      {:web_attachment_stream, ^key, "response.attachment.chunk", %{source: source, value: bytes}} ->
        assert byte_size(bytes) <= 65_536
        send(source, {:web_attachment_ack, key, self()})
        collect_chunks(job, key, [bytes | chunks])

      {ref, {:ok, %{delivered: true}}} when ref == job.ref ->
        Process.demonitor(ref, [:flush])
        chunks |> Enum.reverse() |> IO.iodata_to_binary()
    after
      2_000 -> flunk("delivery did not complete")
    end
  end
end
