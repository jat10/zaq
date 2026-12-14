defmodule Zaq.TestSupport.MaterializationStreamSource do
  @moduledoc false
  alias Zaq.Materialization.Stream, as: MaterializationStream

  def run(sink, mode) do
    MaterializationStream.run(sink, &produce(&1, mode))
  end

  def materialize_record(%{report_to: report_to, size: size, encoding: encoding} = request, _opts) do
    send(report_to, {:buffered_acquisition, node(), self()})

    if request[:blocked],
      do:
        (receive do
           :continue -> :ok
         end)

    bytes = :binary.copy(<<0, 255, 200>>, div(size, 3))
    content = if encoding == "base64", do: Base.encode64(bytes), else: bytes

    {:ok,
     %{
       record: %Zaq.Contracts.Record{
         id: "buffered",
         kind: :file,
         name: "buffered.bin",
         mime_type: "application/octet-stream",
         content: content,
         attributes: %{"encoding" => encoding}
       }
     }}
  end

  defp produce(sink, {:chunks, chunks}) do
    with :ok <-
           MaterializationStream.metadata(sink, %{
             filename: "source",
             content_type: "application/octet-stream"
           }) do
      Enum.reduce_while(chunks, :ok, fn bytes, _ -> stream_chunk(sink, bytes) end)
    end
  end

  defp produce(sink, {:http, url}) do
    Req.get(url,
      retry: false,
      receive_timeout: 30_000,
      connect_options: [protocols: [:http1]],
      into: fn {:data, bytes}, accumulator ->
        case MaterializationStream.chunk(sink, bytes) do
          :ok -> {:cont, accumulator}
          _ -> {:halt, accumulator}
        end
      end
    )
  end

  defp produce(_sink, :failure), do: raise("controlled source failure")

  defp stream_chunk(sink, bytes) do
    case MaterializationStream.chunk(sink, bytes) do
      :ok -> {:cont, :ok}
      error -> {:halt, error}
    end
  end
end
