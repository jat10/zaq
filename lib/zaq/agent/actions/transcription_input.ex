defmodule Zaq.Agent.Actions.TranscriptionInput do
  @moduledoc false

  alias Jido.Action.Error, as: ActionError
  alias Zaq.Agent.Tools.ActionContract
  alias Zaq.Agent.Tools.DataSource.DownloadDocument
  alias Zaq.Contracts.Record
  alias Zaq.Materialization.Handle

  @download_context_keys [
    :actor,
    :incoming,
    :skip_permissions,
    :node_router,
    :config,
    :event_opts,
    :data_source_bridge_module,
    :communication_bridge_module,
    :materialization_handle_opts,
    :materialization_mode,
    :tool_call_id,
    :tool_invocation_path,
    :on_tool_event,
    :tool_event_sink,
    :request_id,
    :run_id
  ]
  @lazy_record_schema Record.zoi_type(verify_provenance: false, allow_handle_only: true)

  def record_schema do
    Zoi.union([
      Zoi.object(%{materialization_handle: Handle.zoi_type()},
        coerce: true,
        unrecognized_keys: :error
      ),
      Zoi.any(metadata: [zaq_semantic_type: Record.semantic_type()])
      |> Zoi.transform({__MODULE__, :parse_record_input, []})
    ])
  end

  def parse_record_input(%Record{} = record, _opts), do: {:ok, record}

  def parse_record_input(%{} = input, _opts) do
    # Provenance authenticates Record identity, not bytes supplied in JSON.
    with nil <- Map.get(input, "content"),
         nil <- Map.get(input, :content),
         {:ok, record} <- Zoi.parse(@lazy_record_schema, input) do
      {:ok, record}
    else
      _ -> {:error, "expected a lazy file Record or a signed materialization handle"}
    end
  end

  def parse_record_input(_input, _opts), do: {:error, "expected a file Record"}

  def materialize(%Record{kind: :file, content: content} = record, context, max_bytes)
      when not is_nil(content),
      do: check_limit(record, effective_limit(context, max_bytes), max_bytes)

  def materialize(
        %Record{kind: :file} = record,
        %{materialization_mode: :signed_record} = context,
        max_bytes
      ),
      do: download(%{record: record}, context, max_bytes)

  def materialize(_input, %{materialization_mode: :signed_record}, _max_bytes),
    do: {:error, :invalid_record}

  def materialize(%Record{kind: :file, materialization_handle: handle}, context, max_bytes),
    do: download_handle(handle, context, max_bytes)

  def materialize(%{materialization_handle: handle} = input, context, max_bytes)
      when map_size(input) == 1,
      do: download_handle(handle, context, max_bytes)

  def materialize(_record, _context, _max_bytes), do: {:error, :invalid_record}

  defp download_handle(handle, context, max_bytes) when is_binary(handle) and handle != "",
    do: download(%{materialization_handle: handle}, context, max_bytes)

  defp download_handle(_handle, _context, _max_bytes), do: {:error, :unavailable_record}

  defp download(params, context, max_bytes) do
    limit = effective_limit(context, max_bytes)

    action_context =
      context
      |> Map.take(@download_context_keys)
      |> Map.put(:materialization_max_bytes, limit)

    opts = [timeout: 0, max_retries: 0, trace_payload: false]

    opts =
      if context[:event_opts][:confidential],
        do: Keyword.put(opts, :log_level, :emergency),
        else: opts

    case ActionContract.execute(DownloadDocument, params, action_context, opts) do
      {:ok, %{record: %Record{kind: :file} = record}} ->
        check_limit(record, limit, max_bytes)

      {:error, %ActionError.ExecutionFailureError{details: %{reason: :file_too_large}}} ->
        {:error, :file_too_large}

      _ ->
        {:error, :unavailable_record}
    end
  end

  defp effective_limit(%{materialization_max_bytes: cap}, max_bytes)
       when is_integer(cap) and cap > 0,
       do: min(cap, max_bytes)

  defp effective_limit(_context, max_bytes), do: max_bytes

  # The Action already enforces its own limit when decoding.
  defp check_limit(%Record{content: content} = record, cap, max_bytes)
       when cap < max_bytes and is_binary(content) and byte_size(content) > cap do
    # Only the final Base64 group can straddle the limit. Let the decoder
    # handle padding instead of decoding every file twice.
    if encoding(record) == "base64" and
         (byte_size(content) <= div(cap, 3) * 4 or match?({:ok, _}, decode(record, cap))) do
      {:ok, record}
    else
      {:error, :file_too_large}
    end
  end

  defp check_limit(record, _cap, _max_bytes), do: {:ok, record}

  defp encoding(%Record{attributes: attrs}),
    do: Map.get(attrs || %{}, "encoding") || Map.get(attrs || %{}, :encoding)

  def decode(%Record{content: content} = record, limit) when is_binary(content) do
    case encoding(record) do
      "base64" when byte_size(content) <= div(limit + 2, 3) * 4 ->
        decode_base64(content, limit)

      raw_encoding when raw_encoding in [nil, "binary"] and byte_size(content) <= limit ->
        {:ok, content}

      _ ->
        {:error, :invalid_content}
    end
  end

  def decode(_record, _limit), do: {:error, :invalid_content}

  defp decode_base64(content, limit) do
    case Base.decode64(content) do
      {:ok, bytes} when byte_size(bytes) <= limit -> {:ok, bytes}
      _ -> {:error, :invalid_content}
    end
  end
end
