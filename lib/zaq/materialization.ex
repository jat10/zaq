defmodule Zaq.Materialization do
  @moduledoc """
  Issues and redeems JSON-safe materialization handles.
  """

  alias Zaq.Agent.Tools.General.DecodeBase64
  alias Zaq.Contracts.Record
  alias Zaq.MapUtils
  alias Zaq.Materialization.{Handle, Registry, Stream}

  @max_nested_materializations 3
  @document_mime_options ["document_mime_type", "export_mime_type"]

  @spec issue(String.t(), map(), keyword()) :: {:ok, String.t()} | {:error, term()}
  defdelegate issue(type, locator, opts \\ []), to: Handle

  @doc "Returns the shared request-time MIME option names for document materializers."
  def document_mime_options, do: @document_mime_options

  @doc "Redeems content, optionally preferring streamed delivery to a trusted request sink."
  @spec materialize(String.t(), map(), String.t(), map(), map() | nil) ::
          {:ok, map()} | {:error, String.t()}
  def materialize(
        handle,
        context \\ %{},
        error_prefix \\ "Materialization failed",
        options \\ %{},
        delivery \\ nil
      )
      when is_binary(handle) and is_map(context) and is_map(options) do
    materialize_handle(handle, context, error_prefix, 0, options, delivery)
  end

  defp materialize_handle(_handle, _context, error_prefix, depth, _options, _delivery)
       when depth >= @max_nested_materializations do
    {:error, "#{error_prefix}: materialization depth exceeded"}
  end

  defp materialize_handle(handle, context, error_prefix, depth, options, delivery) do
    handle_opts = Map.get(context, :materialization_handle_opts, [])

    with {:ok, %{type: type, locator: locator}} <- Handle.verify(handle, handle_opts),
         {:ok, handler, locator, options} <- Registry.resolve(type, locator, options) do
      case materialize_with_handler(handler, locator, context, options, delivery) do
        {:ok, %{delivered: true}} = result when not is_nil(delivery) -> result
        {:ok, payload} -> normalize_payload(payload, context, error_prefix, depth, delivery)
        {:error, reason} -> {:error, "#{error_prefix}: #{delivery_reason(reason, delivery)}"}
        other -> unexpected_response(other, error_prefix, delivery)
      end
    else
      {:error, reason} -> {:error, "#{error_prefix}: #{format_reason(reason)}"}
    end
  end

  @doc "Validates string-keyed materialization options before calling a registered handler."
  @spec materialize_with_handler(module(), map(), map(), map()) :: {:ok, map()} | {:error, term()}
  def materialize_with_handler(handler, locator, context, options, delivery \\ nil)

  def materialize_with_handler(handler, locator, context, options, delivery)
      when is_atom(handler) and is_map(locator) and is_map(context) and is_map(options) do
    with {:ok, options} <- validate_options(options, materialization_options(handler)),
         :ok <- validate_delivery(delivery) do
      cond do
        is_nil(delivery) ->
          handler.do_materialize(locator, context, options)

        function_exported?(handler, :do_materialize, 4) ->
          handler.do_materialize(locator, context, options, delivery)

        true ->
          {:error, :materialization_delivery_unsupported}
      end
    end
  end

  def materialize_with_handler(_handler, _locator, _context, _options, _delivery),
    do: {:error, :invalid_materialization_locator}

  @doc "Acquires on the source node, using its advertised incremental callback or local buffered operation."
  def acquire_and_deliver(delivery, context, acquire, incremental \\ nil) do
    with true <- is_map(delivery) || {:error, :invalid_materialization_delivery},
         :ok <- validate_delivery(delivery) do
      sink =
        Map.put(
          delivery.sink,
          :delivery_metadata,
          Map.take(delivery, [:metadata, :inherited_metadata])
        )

      Stream.run(sink, &acquire_content(acquire, incremental, context, &1))
    end
  end

  defp acquire_content(_acquire, incremental, _context, sink) when is_function(incremental, 1),
    do: delivered_result(incremental.(sink))

  defp acquire_content(acquire, _incremental, context, sink),
    do: acquire_buffered(acquire, context, sink)

  defp acquire_buffered(acquire, context, sink) do
    with {:ok, payload} <- acquire.(),
         {:ok, %{record: record}} <-
           normalize_payload(payload, context, "File unavailable", 0, :source) do
      metadata = Map.get(payload, :delivery_metadata, %{})

      record = %{
        record
        | name: record.name || metadata[:filename],
          mime_type: record.mime_type || metadata[:content_type]
      }

      deliver_record(record, sink)
    else
      {:error, reason} when is_atom(reason) -> {:error, reason}
      _ -> {:error, :materialization_acquisition_failed}
    end
  end

  defp deliver_record(%Record{content: nil, materialization_handle: handle} = record, _sink)
       when is_binary(handle), do: {:ok, %{record: record}}

  defp deliver_record(record, sink) do
    with {:ok, bytes} <- content_bytes(record),
         :ok <- deliver_metadata(sink, %{filename: record.name, content_type: record.mime_type}),
         :ok <- Stream.chunk(sink, bytes) do
      {:ok, %{delivered: true}}
    end
  end

  defp delivered_result(:ok), do: {:ok, %{delivered: true}}
  defp delivered_result({:ok, %{delivered: true}}), do: {:ok, %{delivered: true}}
  defp delivered_result({:error, reason}) when is_atom(reason), do: {:error, reason}
  defp delivered_result(_), do: {:error, :materialization_acquisition_failed}

  @doc "Projects representation metadata without replacing an acquired/export MIME with a lazy source MIME."
  def deliver_metadata(sink, metadata) do
    defaults = Map.get(sink, :delivery_metadata, %{})
    inherited = Map.get(defaults, :inherited_metadata, %{})
    fallback = Map.get(defaults, :metadata, %{})

    metadata =
      metadata
      |> Map.put(
        :filename,
        inherited[:filename] || metadata[:filename] || fallback[:filename] || "attachment"
      )
      |> Map.put(
        :content_type,
        metadata[:content_type] || inherited[:content_type] || fallback[:content_type] ||
          "application/octet-stream"
      )

    Stream.metadata(sink, metadata)
  end

  @doc "Decodes byte-bearing content using its declared Record encoding."
  def content_bytes(
        %Record{kind: :file, content: nil, size: 0, materialization_handle: nil} = record
      ),
      do: content_bytes(%{record | content: ""})

  def content_bytes(%Record{content: content, attributes: attributes}) when is_binary(content) do
    case encoding_from_attrs(attributes) do
      "base64" ->
        case Jido.Exec.run(DecodeBase64, %{data: content, variant: "standard"}, %{}) do
          {:ok, %{decoded: bytes}} -> {:ok, bytes}
          _ -> {:error, :invalid_materialized_content}
        end

      value when value in [nil, "binary", "utf-8"] ->
        {:ok, content}

      _ ->
        {:error, :invalid_materialized_content}
    end
  end

  def content_bytes(_), do: {:error, :invalid_materialized_content}

  defp validate_delivery(nil), do: :ok

  defp validate_delivery(
         %{prefer_stream: true, sink: %{owner: owner, reference: reference}} = delivery
       )
       when is_pid(owner) and is_reference(reference) do
    if Map.keys(delivery) -- [:prefer_stream, :sink, :metadata, :inherited_metadata] == [] and
         (not Map.has_key?(delivery.sink, :dispatcher) or is_pid(delivery.sink.dispatcher)) and
         valid_delivery_metadata?(Map.get(delivery, :metadata, %{})) and
         valid_delivery_metadata?(Map.get(delivery, :inherited_metadata, %{})),
       do: :ok,
       else: {:error, :invalid_materialization_delivery}
  end

  defp validate_delivery(_), do: {:error, :invalid_materialization_delivery}

  defp valid_delivery_metadata?(metadata) when is_map(metadata) do
    Enum.all?(metadata, fn {key, value} ->
      key in [:filename, :content_type] and (is_nil(value) or is_binary(value))
    end)
  end

  defp valid_delivery_metadata?(_), do: false

  defp inherit_metadata(nil, _record), do: nil

  defp inherit_metadata(delivery, record) do
    metadata =
      %{filename: record.name, content_type: record.mime_type}
      |> Map.reject(fn {_, value} -> is_nil(value) end)

    Map.update(delivery, :inherited_metadata, metadata, &Map.merge(metadata, &1))
  end

  defp delivery_reason(reason, nil), do: format_reason(reason)
  defp delivery_reason(reason, _delivery) when is_atom(reason), do: inspect(reason)
  defp delivery_reason(_reason, _delivery), do: "content unavailable"

  defp unexpected_response(other, prefix, nil),
    do: {:error, "#{prefix}: unexpected materialize response #{inspect(other)}"}

  defp unexpected_response(_other, prefix, _delivery),
    do: {:error, "#{prefix}: unexpected materialize response"}

  defp materialization_options(handler) do
    if Code.ensure_loaded?(handler) and function_exported?(handler, :materialization_options, 0),
      do: handler.materialization_options(),
      else: []
  end

  defp validate_options(options, allowed_options) do
    allowed_options = Enum.map(allowed_options, &to_string/1)

    cond do
      Enum.any?(Map.keys(options), &(not is_binary(&1))) ->
        {:error, :invalid_materialization_options}

      Map.keys(options) -- allowed_options != [] ->
        {:error, :invalid_materialization_options}

      true ->
        {:ok, options}
    end
  end

  defp normalize_payload(%{record: %Record{} = record}, context, prefix, depth, delivery),
    do: normalize_record(record, context, prefix, depth, delivery)

  defp normalize_payload(%{record: %{} = record}, context, prefix, depth, delivery),
    do: normalize_record(record, context, prefix, depth, delivery)

  defp normalize_payload(%{"record" => %{} = record}, context, prefix, depth, delivery),
    do: normalize_record(record, context, prefix, depth, delivery)

  defp normalize_payload(%{content: content} = payload, _context, _prefix, _depth, _delivery),
    do:
      {:ok,
       %{
         record: put_encoding(%Record{id: "materialized", kind: :file, content: content}, payload)
       }}

  defp normalize_payload(%{"content" => content} = payload, _context, _prefix, _depth, _delivery),
    do:
      {:ok,
       %{
         record: put_encoding(%Record{id: "materialized", kind: :file, content: content}, payload)
       }}

  defp normalize_payload(other, _context, error_prefix, _depth, delivery),
    do: unexpected_response(other, error_prefix, delivery)

  defp normalize_record(
         %Record{content: nil, materialization_handle: handle} = record,
         _context,
         _prefix,
         _depth,
         :source
       )
       when is_binary(handle), do: {:ok, %{record: record}}

  defp normalize_record(
         %Record{content: nil, materialization_handle: handle} = record,
         context,
         prefix,
         depth,
         delivery
       )
       when is_binary(handle) do
    result =
      materialize_handle(
        handle,
        context,
        prefix,
        depth + 1,
        %{},
        inherit_metadata(delivery, record)
      )

    case result do
      {:ok, %{record: nested}} -> {:ok, %{record: merge_record(record, nested)}}
      other -> other
    end
  end

  defp normalize_record(%Record{} = record, _context, _prefix, _depth, _delivery),
    do: {:ok, %{record: clear_handle(record)}}

  defp normalize_record(%{} = map, context, prefix, depth, delivery) do
    with {:ok, record} <- Record.from_map(map) do
      normalize_record(record, context, prefix, depth, delivery)
    end
  end

  defp merge_record(%Record{} = original, %Record{} = materialized) do
    clear_handle(%{
      original
      | content: materialized.content,
        attributes: merge_encoding(original.attributes, materialized)
    })
  end

  defp clear_handle(%Record{} = record), do: %{record | materialization_handle: nil}

  defp put_encoding(%Record{} = record, payload) do
    case encoding(payload) do
      nil -> record
      value -> %{record | attributes: Map.put(record.attributes || %{}, "encoding", value)}
    end
  end

  defp merge_encoding(attrs, materialized) do
    case encoding(materialized) do
      nil -> attrs || %{}
      value -> Map.put(attrs || %{}, "encoding", value)
    end
  end

  defp encoding(%Record{attributes: attrs}), do: encoding_from_attrs(attrs)

  defp encoding(%{} = map) do
    MapUtils.fetch(map, :encoding) || encoding_from_attrs(MapUtils.fetch(map, :attributes))
  end

  defp encoding_from_attrs(attrs) when is_map(attrs),
    do: Map.get(attrs, "encoding") || Map.get(attrs, :encoding)

  defp encoding_from_attrs(_attrs), do: nil

  defp format_reason(reason) when is_binary(reason), do: reason
  defp format_reason(reason), do: inspect(reason)
end
