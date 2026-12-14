defmodule Zaq.Materialization.Stream do
  @moduledoc """
  Couples one materialization request to its authenticated HTTP process.

  Source code runs on the provider node and sends one private chunk at a time.
  The HTTP owner acknowledges after revalidating its session and writing the
  chunk. References never enter browser descriptors, URLs, or shared chat PubSub.

  A local watchdog monitors the original HTTP owner and initiating dispatch task,
  including across nodes. It cancels blocked I/O on either process's death.
  HTTP owns the first-byte/read deadline; each chunk waits at most 30 seconds
  for its acknowledgement. There is no total size or duration cap.
  """

  @chunk_bytes 65_536
  @timeout_ms 30_000
  @type sink :: %{
          required(:owner) => pid(),
          required(:reference) => reference(),
          optional(atom()) => term()
        }

  @doc "Runs a local source under request ownership; callbacks and I/O stay on this node."
  @spec run(sink(), (sink() -> term())) :: term()
  def run(%{owner: owner, reference: reference} = sink, source)
      when is_pid(owner) and is_reference(reference) and is_function(source, 1) do
    producer = self()
    dispatcher = Map.get(sink, :dispatcher, producer)
    guard = spawn_link(fn -> watch(owner, dispatcher, producer, reference) end)
    sink = Map.put(sink, :guard, guard)
    notify(sink, "response.attachment.started", %{source: producer, guard: guard})

    try do
      source.(sink)
    after
      send(guard, {:finished, reference})
    end
  end

  def run(_sink, _source), do: {:error, :invalid_stream_owner}

  @doc "Offers metadata before file acquisition and waits for HTTP readiness."
  @spec metadata(sink(), map()) :: :ok | {:error, :timeout}
  def metadata(sink, metadata) when is_map(metadata),
    do: deliver(sink, "response.attachment.metadata", metadata)

  @doc "Delivers binary bytes in acknowledged chunks of at most 64 KiB."
  @spec chunk(sink(), binary()) :: :ok | {:error, :timeout}
  def chunk(_sink, <<>>), do: :ok

  def chunk(sink, bytes) when is_binary(bytes) and byte_size(bytes) > @chunk_bytes do
    <<chunk::binary-size(@chunk_bytes), rest::binary>> = bytes
    with :ok <- chunk(sink, chunk), do: chunk(sink, rest)
  end

  def chunk(sink, bytes) when is_binary(bytes),
    do: deliver(sink, "response.attachment.chunk", bytes)

  @doc "Signals completion or safe failure without forwarding provider details."
  @spec finish(sink(), term()) :: :ok
  def finish(sink, result) do
    type =
      if result == :ok or match?({:ok, _}, result),
        do: "response.attachment.complete",
        else: "response.attachment.failed"

    notify(sink, type, nil)
    :ok
  end

  defp deliver(%{owner: owner, reference: reference} = sink, type, payload) do
    notify(sink, type, %{source: self(), value: payload})

    receive do
      {:web_attachment_ack, ^reference, ^owner} ->
        :ok
    after
      @timeout_ms -> {:error, :timeout}
    end
  end

  defp notify(%{owner: owner, reference: reference}, type, payload),
    do: send(owner, {:web_attachment_stream, reference, type, payload})

  defp watch(owner, dispatcher, producer, reference) do
    monitors = {Process.monitor(owner), Process.monitor(dispatcher), Process.monitor(producer)}
    await_owner(owner, producer, reference, monitors)
  end

  defp await_owner(owner, producer, reference, {owner_ref, dispatcher_ref, producer_ref}) do
    receive do
      {:finished, ^reference} ->
        :ok

      {:web_attachment_cancel, ^reference, ^owner} ->
        Process.exit(producer, :kill)

      {:DOWN, ^producer_ref, :process, _, _} ->
        :ok

      {:DOWN, monitor, :process, _, _} when monitor in [owner_ref, dispatcher_ref] ->
        Process.exit(producer, :kill)
    end
  end
end
