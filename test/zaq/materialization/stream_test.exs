defmodule Zaq.Materialization.StreamTest do
  use ExUnit.Case, async: true
  use ExUnitProperties

  alias Zaq.Materialization.Stream, as: MaterializationStream

  setup do
    %{tasks: start_supervised!(Task.Supervisor)}
  end

  property "metadata readiness precedes source reads and exact binary chunks stay bounded", %{
    tasks: tasks
  } do
    check all(bytes <- binary(max_length: 180_000), max_runs: 25) do
      owner = self()
      reference = make_ref()
      sink = %{owner: owner, reference: reference}

      task =
        Task.Supervisor.async_nolink(tasks, fn ->
          MaterializationStream.run(sink, fn sink ->
            with :ok <- MaterializationStream.metadata(sink, %{size: byte_size(bytes)}) do
              send(owner, {:source_read, reference})
              MaterializationStream.chunk(sink, bytes)
            end
          end)
        end)

      assert_receive {:web_attachment_stream, ^reference, "response.attachment.started", _}

      assert_receive {:web_attachment_stream, ^reference, "response.attachment.metadata",
                      %{source: source, value: %{size: size}}}

      assert size == byte_size(bytes)
      refute_received {:source_read, ^reference}
      send(source, {:web_attachment_ack, reference, self()})
      assert drain(reference, byte_size(bytes), []) == bytes
      assert :ok = Task.await(task)
    end
  end

  test "one unacknowledged chunk prevents source progress", %{tasks: tasks} do
    {task, sink, source, _guard} =
      source(tasks, self(), fn sink ->
        with :ok <- MaterializationStream.chunk(sink, "first"),
             do: MaterializationStream.chunk(sink, "second")
      end)

    reference = sink.reference

    assert_receive {:web_attachment_stream, ^reference, "response.attachment.chunk",
                    %{value: "first"}}

    refute_receive {:web_attachment_stream, ^reference, "response.attachment.chunk",
                    %{value: "second"}},
                   30

    send(source, {:web_attachment_ack, make_ref(), self()})

    refute_receive {:web_attachment_stream, ^reference, "response.attachment.chunk",
                    %{value: "second"}},
                   30

    send(source, {:web_attachment_ack, reference, self()})

    assert_receive {:web_attachment_stream, ^reference, "response.attachment.chunk",
                    %{value: "second"}}

    send(source, {:web_attachment_ack, reference, self()})
    assert :ok = Task.await(task)
  end

  test "explicit cancellation terminates a source blocked before its first read", %{tasks: tasks} do
    {task, sink, source, guard} =
      source(tasks, self(), fn _ ->
        receive do
          :never -> :ok
        end
      end)

    monitor = Process.monitor(source)
    send(guard, {:web_attachment_cancel, sink.reference, self()})
    assert_receive {:DOWN, ^monitor, :process, ^source, :killed}
    assert {:exit, :killed} = Task.yield(task)
  end

  test "owner death terminates a blocked source independently of dispatch lifetime", %{
    tasks: tasks
  } do
    parent = self()
    owner = spawn(fn -> forward_start(parent) end)
    sink = %{owner: owner, reference: make_ref()}

    task =
      Task.Supervisor.async_nolink(tasks, fn ->
        MaterializationStream.run(sink, fn _ ->
          receive do
            :never -> :ok
          end
        end)
      end)

    assert_receive {:started, %{source: source}}
    monitor = Process.monitor(source)
    send(owner, :stop)
    assert_receive {:DOWN, ^monitor, :process, ^source, :killed}
    assert {:exit, :killed} = Task.yield(task)
  end

  test "a missing server-derived owner or reference cannot start work" do
    assert {:error, :invalid_stream_owner} =
             MaterializationStream.run(%{owner: self()}, fn _ -> flunk() end)

    assert {:error, :invalid_stream_owner} =
             MaterializationStream.run(%{owner: self(), reference: "browser-input"}, fn _ ->
               flunk()
             end)
  end

  @tag timeout: 40_000
  test "nested source guards do not impose a total transfer duration cap", %{tasks: tasks} do
    owner = self()
    reference = make_ref()
    sink = %{owner: owner, reference: reference}

    task =
      Task.Supervisor.async_nolink(tasks, fn ->
        MaterializationStream.run(sink, fn outer ->
          MaterializationStream.run(Map.drop(outer, [:guard]), fn inner ->
            Enum.reduce_while(1..31, :ok, fn _, _ ->
              Process.send_after(self(), :transfer_tick, 1_000)

              receive do
                :transfer_tick -> :ok
              end

              case MaterializationStream.chunk(inner, "x") do
                :ok -> {:cont, :ok}
                error -> {:halt, error}
              end
            end)
          end)
        end)
      end)

    assert_receive {:web_attachment_stream, ^reference, "response.attachment.started", _}
    assert_receive {:web_attachment_stream, ^reference, "response.attachment.started", _}
    assert drain_slow(reference, 31) == :ok
    assert Task.await(task) == :ok
  end

  defp drain_slow(_reference, 0), do: :ok

  defp drain_slow(reference, count) do
    assert_receive {:web_attachment_stream, ^reference, "response.attachment.chunk",
                    %{source: source, value: "x"}},
                   2_000

    send(source, {:web_attachment_ack, reference, self()})
    drain_slow(reference, count - 1)
  end

  defp forward_start(parent) do
    receive do
      {:web_attachment_stream, _, "response.attachment.started", frame} ->
        send(parent, {:started, frame})
    end

    receive do
      :stop -> :ok
    end
  end

  defp source(tasks, owner, callback) do
    sink = %{owner: owner, reference: make_ref()}
    reference = sink.reference

    task =
      Task.Supervisor.async_nolink(tasks, fn -> MaterializationStream.run(sink, callback) end)

    assert_receive {:web_attachment_stream, ^reference, "response.attachment.started",
                    %{source: source, guard: guard}}

    {task, sink, source, guard}
  end

  defp drain(_reference, 0, chunks), do: chunks |> Enum.reverse() |> IO.iodata_to_binary()

  defp drain(reference, remaining, chunks) do
    assert_receive {:web_attachment_stream, ^reference, "response.attachment.chunk",
                    %{source: source, value: bytes}}

    assert byte_size(bytes) <= 65_536
    send(source, {:web_attachment_ack, reference, self()})
    drain(reference, remaining - byte_size(bytes), [bytes | chunks])
  end
end
