defmodule Zaq.Materialization.StreamDistributedTest do
  use ExUnit.Case, async: false
  @moduletag :integration
  @receive_timeout 2_000

  alias Zaq.{Event, NodeRouter}
  alias Zaq.TestSupport.MaterializationStreamSource

  setup do
    assert Node.alive?(),
           "run with elixir --sname zaq_stream_tests -S mix test --include integration"

    {:ok, peer, remote} =
      :peer.start_link(%{
        name: :zaq_stream_source_test,
        connection: :standard_io,
        args: [~c"+S", ~c"2"]
      })

    :ok = :erpc.call(remote, :code, :add_paths, [:code.get_path()])
    {:ok, _} = :erpc.call(remote, Application, :ensure_all_started, [:req])
    {:ok, _} = :erpc.call(remote, Application, :ensure_all_started, [:jido_action])

    for role <- [Zaq.Storage.Supervisor, Zaq.Channels.Supervisor] do
      role_owner = :erpc.call(remote, :erlang, :spawn, [:timer, :sleep, [:infinity]])
      true = :erpc.call(remote, Process, :register, [role_owner, role])
    end

    on_exit(fn ->
      try do
        :peer.stop(peer)
      catch
        :exit, _ -> :ok
      end
    end)

    %{peer: peer, remote: remote, tasks: start_supervised!(Task.Supervisor)}
  end

  test "actual same-node and remote routing keeps binary bytes demand-bound", ctx do
    for target <- [node(), ctx.remote] do
      {job, key} = dispatch(ctx, target, {:chunks, [<<0, 255>>, "second"]})

      assert_receive {:web_attachment_stream, ^key, "response.attachment.started",
                      %{source: source}},
                     @receive_timeout

      assert node(source) == target

      assert_receive {:web_attachment_stream, ^key, "response.attachment.metadata", _},
                     @receive_timeout

      acknowledge(source, key, self())

      assert_receive {:web_attachment_stream, ^key, "response.attachment.chunk",
                      %{value: <<0, 255>>}},
                     @receive_timeout

      refute_receive {:web_attachment_stream, ^key, "response.attachment.chunk",
                      %{value: "second"}},
                     30

      acknowledge(source, key, self())

      assert_receive {:web_attachment_stream, ^key, "response.attachment.chunk",
                      %{value: "second"}},
                     @receive_timeout

      acknowledge(source, key, self())
      assert %{response: :ok} = Task.await(job)
    end
  end

  test "explicit cancellation interrupts remote pending I/O", ctx do
    {job, key} = dispatch(ctx, ctx.remote, {:chunks, ["first"]})

    assert_receive {:web_attachment_stream, ^key, "response.attachment.started",
                    %{source: source, guard: guard}},
                   @receive_timeout

    monitor = Process.monitor(source)
    send(guard, {:web_attachment_cancel, key, self()})
    assert_receive {:DOWN, ^monitor, :process, ^source, :killed}, @receive_timeout
    assert %{response: {:error, {:rpc_failed, _, _}}} = Task.await(job)
  end

  test "dispatch death closes actual upstream HTTP while waiting for first headers", ctx do
    owner = self()
    {:ok, listener} = :gen_tcp.listen(0, [:binary, active: false, reuseaddr: true])
    {:ok, {_address, port}} = :inet.sockname(listener)

    server =
      Task.Supervisor.async_nolink(ctx.tasks, fn ->
        {:ok, socket} = :gen_tcp.accept(listener, 2_000)
        {:ok, _} = :gen_tcp.recv(socket, 0, 2_000)
        send(owner, :upstream_waiting)
        assert {:error, :closed} = :gen_tcp.recv(socket, 0, 2_000)
        :gen_tcp.close(socket)
        :gen_tcp.close(listener)
      end)

    {job, key} = dispatch(ctx, ctx.remote, {:http, "http://127.0.0.1:#{port}/source"})

    assert_receive {:web_attachment_stream, ^key, "response.attachment.started",
                    %{source: source}},
                   @receive_timeout

    assert_receive :upstream_waiting, @receive_timeout
    monitor = Process.monitor(source)
    Task.shutdown(job, :brutal_kill)
    assert_receive {:DOWN, ^monitor, :process, ^source, :killed}, @receive_timeout
    assert :ok = Task.await(server)
  end

  test "owner death and source failure settle remote routing", ctx do
    parent = self()

    owner =
      spawn(fn ->
        receive do
          {:web_attachment_stream, _, "response.attachment.started", frame} ->
            send(parent, {:source, frame.source})
        end

        receive do
          :stop -> :ok
        end
      end)

    {job, _key} = dispatch(ctx, ctx.remote, {:chunks, ["first"]}, owner)
    assert_receive {:source, source}, @receive_timeout
    monitor = Process.monitor(source)
    send(owner, :stop)
    assert_receive {:DOWN, ^monitor, :process, ^source, :killed}, @receive_timeout
    assert %{response: {:error, {:rpc_failed, _, _}}} = Task.await(job)
    {failed, _} = dispatch(ctx, ctx.remote, :failure)
    assert %{response: {:error, {:rpc_failed, _, _}}} = Task.await(failed)
  end

  test "producer node death settles the original owner's request", ctx do
    {job, key} = dispatch(ctx, ctx.remote, {:chunks, ["first"]})

    assert_receive {:web_attachment_stream, ^key, "response.attachment.started", _},
                   @receive_timeout

    :peer.stop(ctx.peer)
    assert %{response: {:error, {:rpc_failed, _, _}}} = Task.await(job)
  end

  test "buffered acquisition stays on the remote source and RPC returns only completion", ctx do
    for {size, encoding} <- [{210_000, "binary"}, {210_000, "base64"}, {0, "binary"}] do
      {job, key} = dispatch_buffered(ctx, size, encoding)
      assert_receive {:buffered_acquisition, remote, source}, @receive_timeout
      assert remote == ctx.remote
      assert node(source) == remote

      assert_receive {:web_attachment_stream, ^key, "response.attachment.metadata",
                      %{value: metadata}},
                     @receive_timeout

      assert metadata.filename == "buffered.bin"
      refute_receive {:web_attachment_stream, ^key, "response.attachment.chunk", _}, 30
      acknowledge(source, key, self())

      assert collect_buffered(key, size, ctx.remote, []) ==
               :binary.copy(<<0, 255, 200>>, div(size, 3))

      assert %{response: {:ok, %{delivered: true}}, request: request} = Task.await(job)
      refute Map.has_key?(request, :content)
    end
  end

  test "remote buffered acquisition is canceled while waiting before content exists", ctx do
    {job, key} = dispatch_buffered(ctx, 210_000, "binary", true)

    assert_receive {:web_attachment_stream, ^key, "response.attachment.started", %{guard: guard}},
                   @receive_timeout

    assert_receive {:buffered_acquisition, remote, source}, @receive_timeout
    assert remote == ctx.remote
    monitor = Process.monitor(source)
    send(guard, {:web_attachment_cancel, key, self()})
    assert_receive {:DOWN, ^monitor, :process, ^source, :killed}, @receive_timeout
    assert %{response: {:error, {:rpc_failed, _, _}}} = Task.await(job)
    refute_received {:web_attachment_stream, ^key, "response.attachment.chunk", _}
  end

  defp dispatch_buffered(ctx, size, encoding, blocked \\ false) do
    owner = self()
    key = make_ref()

    job =
      Task.Supervisor.async_nolink(ctx.tasks, fn ->
        event =
          Event.new(
            %{
              size: size,
              encoding: encoding,
              report_to: owner,
              blocked: blocked,
              delivery: %{
                prefer_stream: true,
                sink: %{owner: owner, reference: key, dispatcher: self()}
              }
            },
            :channels,
            opts: [
              action: :materialize_record,
              confidential: true,
              communication_bridge_module: MaterializationStreamSource
            ]
          )

        NodeRouter.dispatch(event, %{
          whereis_fn: fn _ -> nil end,
          node_list_fn: fn -> [ctx.remote] end
        })
      end)

    {job, key}
  end

  defp collect_buffered(_key, 0, _remote, chunks),
    do: chunks |> Enum.reverse() |> IO.iodata_to_binary()

  defp collect_buffered(key, remaining, remote, chunks) do
    assert_receive {:web_attachment_stream, ^key, "response.attachment.chunk",
                    %{source: source, value: bytes}},
                   @receive_timeout

    assert node(source) == remote
    assert byte_size(bytes) <= 65_536
    acknowledge(source, key, self())
    collect_buffered(key, remaining - byte_size(bytes), remote, [bytes | chunks])
  end

  defp dispatch(ctx, target, mode, owner \\ self()) do
    key = make_ref()

    runtime =
      if target == node(),
        do: %{},
        else: %{whereis_fn: fn _ -> nil end, node_list_fn: fn -> [target] end}

    job =
      Task.Supervisor.async_nolink(ctx.tasks, fn ->
        sink = %{owner: owner, reference: key, dispatcher: self()}

        # A controlled legacy invocation tests routing; production uses fixed materialization actions.
        event =
          Event.new(
            %{module: MaterializationStreamSource, function: :run, args: [sink, mode]},
            :storage,
            opts: [action: :invoke, confidential: true]
          )

        NodeRouter.dispatch(event, runtime)
      end)

    {job, key}
  end

  defp acknowledge(source, key, owner), do: send(source, {:web_attachment_ack, key, owner})
end
