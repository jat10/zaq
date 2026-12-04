defmodule Zaq.Channels.JidoChatBridge.MattermostFileDeliveryTest do
  use ExUnit.Case, async: true

  alias Zaq.Channels.{Bridge, JidoChatBridge, TransportRequirements}
  alias Zaq.Channels.Delivery.{Attachments, Executor, Preparation, Result}
  alias Zaq.ConnectorConfig.FileSettings
  alias Zaq.Contracts.Record
  alias Zaq.Engine.Messages.Outgoing

  defmodule HTTP do
    @moduledoc false
    import Plug.Conn

    def init(opts), do: opts

    def call(conn, opts) do
      {:ok, body, conn} = read_body(conn, length: 20_000_000)

      {status, response} =
        case conn.request_path do
          "/api/v4/files" ->
            names =
              Regex.scan(~r/filename="([^"]+)"/, body, capture: :all_but_first) |> List.flatten()

            send(opts[:owner], {:http_upload, names, byte_size(body)})
            {200, %{"file_infos" => Enum.map(names, &%{"id" => file_id(&1)})}}

          "/api/v4/posts" ->
            post = Jason.decode!(body)
            send(opts[:owner], {:http_post, post})

            if opts[:reject_publication],
              do: {400, %{"message" => "rejected"}},
              else: {201, Map.put(post, "id", "post-#{System.unique_integer([:positive])}")}
        end

      conn
      |> put_resp_header("connection", "close")
      |> put_resp_content_type("application/json")
      |> send_resp(status, Jason.encode!(response))
    end

    def file_id(name),
      do: Base.encode16(:crypto.hash(:sha256, name), case: :lower) |> binary_part(0, 26)
  end

  setup do
    assert Application.get_env(:jido_chat_mattermost, :max_file_size) == nil
    :ok
  end

  test "missing and invalid required limits fail configuration before lazy acquisition or HTTP" do
    for limit <- [nil, 0, -1, "5000000"] do
      settings = if is_nil(limit), do: %{}, else: %{"max_attachment_bytes" => limit}
      connection = connection(settings |> Map.put("send_on_file_failure", false))

      outgoing =
        outgoing([%Record{id: "lazy", kind: :file, materialization_handle: "unredeemed"}])

      assert {:ok, snapshot} =
               Bridge.capability_snapshot_for_connection(JidoChatBridge, connection)

      assert snapshot.file_delivery.limits.max_attachment_bytes.required
      assert {:error, %{"max_attachment_bytes" => _}} = FileSettings.validate(settings, snapshot)

      assert {:error, {:invalid_configuration, %{"max_attachment_bytes" => _}}} =
               requirements = TransportRequirements.resolve(snapshot, connection)

      assert {:error, _} = plan = Attachments.build_plan(outgoing, requirements)

      assert {:error, %{stage: :configuration}, result} =
               Executor.execute(outgoing, plan, JidoChatBridge, connection)

      assert {:ok, %{confirmed_attachment_count: 0, confirmed_message_count: 0}} =
               Result.safe_evidence(result)

      refute_received {:http_upload, _, _}
      refute_received {:http_post, _}
    end
  end

  test "a configured decimal 5 MB limit prepares exact bytes, uploads and confirms publication" do
    connection = connection(%{"max_attachment_bytes" => 5_000_000})
    outgoing = outgoing([file(1, :binary.copy("x", 5_000_000))])
    plan = plan(outgoing, connection)
    assert plan.requirements.max_attachment_bytes == 5_000_000
    assert plan.requirements.max_attachments_per_message == 10
    assert plan.requirements.max_upload_request_bytes == :not_applicable
    assert {:ok, preparation} = Preparation.start(outgoing, plan)
    assert {:ok, files, preparation} = Preparation.acquire_group(preparation, 0)
    step = Enum.find(plan.steps, &(&1.operation == :upload))

    assert {:ok, prepared, _} =
             Preparation.prepare_step(
               preparation,
               step.id,
               %{attachments: files},
               JidoChatBridge,
               connection
             )

    assert prepared.size_bytes == byte_size(prepared.request.body)
    assert prepared.size_bytes > 5_000_000

    assert prepared.request.files == [
             %{
               filename: "file-1.dat",
               content_type: "application/octet-stream",
               size_bytes: 5_000_000
             }
           ]

    refute_received {:http_upload, _, _}

    assert {:ok, result} = Executor.execute(outgoing, plan, JidoChatBridge, connection)
    assert_receive {:http_upload, ["file-1.dat"], size}
    assert size == prepared.size_bytes
    id = HTTP.file_id("file-1.dat")
    assert_receive {:http_post, %{"file_ids" => [^id], "message" => "answer"}}
    assert [%{confirmation: :confirmed, message_id: id}] = Result.confirmed_receipts(result)
    assert is_binary(id)

    assert {:ok, %{confirmed_attachment_count: 1, confirmed_message_count: 1, parts: []}} =
             Result.safe_evidence(result)

    refute_received {:http_upload, _, _}
    refute_received {:http_post, _}
  end

  test "actual oversized bytes fail before upload; continue confirms only text and abort sends nothing" do
    for continue? <- [true, false] do
      connection =
        connection(%{"max_attachment_bytes" => 5_000_000, "send_on_file_failure" => continue?})

      outgoing = outgoing([file(1, :binary.copy("x", 5_000_001))])
      plan = plan(outgoing, connection)
      response = Executor.execute(outgoing, plan, JidoChatBridge, connection)

      result =
        case response do
          {:ok, result} -> result
          {:error, _, result} -> result
        end

      assert {:ok, evidence} = Result.safe_evidence(result)
      assert evidence.confirmed_attachment_count == 0
      assert evidence.confirmed_message_count == if(continue?, do: 1, else: 0)
      assert Enum.any?(evidence.parts, &(&1.reason == :size_limit))
      refute_received {:http_upload, _, _}
      if continue?, do: assert_receive({:http_post, %{"message" => "answer"}})
      refute_received {:http_post, _}
    end
  end

  test "distinct connectors retain their once-resolved limits through preparation" do
    connection = connection(%{"max_attachment_bytes" => 100})
    outgoing = outgoing([file(1, :binary.copy("x", 101))])
    small_plan = plan(outgoing, connection)
    large_connection = put_in(connection.settings["file_delivery"]["max_attachment_bytes"], 101)
    large_plan = plan(outgoing, large_connection)
    assert small_plan.requirements.max_attachment_bytes == 100
    assert large_plan.requirements.max_attachment_bytes == 101

    # Preparation consumes the plan's resolved limit even if the caller's settings differ.
    assert {:ok, result} = Executor.execute(outgoing, large_plan, JidoChatBridge, connection)
    assert {:ok, %{confirmed_attachment_count: 1}} = Result.safe_evidence(result)
    assert_receive {:http_upload, ["file-1.dat"], _}
    id = HTTP.file_id("file-1.dat")
    assert_receive {:http_post, %{"file_ids" => [^id]}}

    assert {:ok, result} =
             Executor.execute(outgoing, small_plan, JidoChatBridge, large_connection)

    assert {:ok, %{confirmed_attachment_count: 0}} = Result.safe_evidence(result)
    assert_receive {:http_post, %{"message" => "answer"}}
    refute_received {:http_upload, _, _}
  end

  test "eleven files keep PR4 groups of ten plus one through upload, publication and confirmation" do
    connection =
      connection(%{"max_attachment_bytes" => 5_000_000, "max_attachments_per_message" => 10})

    outgoing = outgoing(for index <- 1..11, do: file(index, "proof"))
    plan = plan(outgoing, connection)
    assert Enum.map(plan.groups, &length(&1.attachment_refs)) == [10, 1]
    assert {:ok, result} = Executor.execute(outgoing, plan, JidoChatBridge, connection)
    assert_receive {:http_upload, first, _}
    assert_receive {:http_upload, ["file-11.dat"], _}
    assert first == Enum.map(1..10, &"file-#{&1}.dat")
    assert_receive {:http_post, %{"file_ids" => first_ids}}
    assert first_ids == Enum.map(first, &HTTP.file_id/1)
    last_id = HTTP.file_id("file-11.dat")
    assert_receive {:http_post, %{"file_ids" => [^last_id]}}
    assert length(Result.confirmed_receipts(result)) == 2

    assert {:ok, %{confirmed_attachment_count: 11, confirmed_message_count: 2, parts: []}} =
             Result.safe_evidence(result)

    refute_received {:http_upload, _, _}
    refute_received {:http_post, _}
  end

  test "uploaded files remain unconfirmed when publication is rejected" do
    connection = connection(%{"max_attachment_bytes" => 100}, reject_publication: true)
    outgoing = outgoing([file(1, "proof")])

    assert {:error, %{outcome: :failed, reason: :rejected, provider_code: 400}, result} =
             Executor.execute(outgoing, plan(outgoing, connection), JidoChatBridge, connection)

    assert_receive {:http_upload, ["file-1.dat"], _}
    id = HTTP.file_id("file-1.dat")
    assert_receive {:http_post, %{"file_ids" => [^id]}}
    assert Result.confirmed_receipts(result) == []

    assert {:ok, %{confirmed_attachment_count: 0, confirmed_message_count: 0}} =
             Result.safe_evidence(result)
  end

  defp connection(settings, opts \\ []) do
    server =
      start_supervised!(
        {Bandit, plug: {HTTP, [owner: self()] ++ opts}, port: 0, ip: {127, 0, 0, 1}},
        id: make_ref()
      )

    {:ok, {_, port}} = ThousandIsland.listener_info(server)

    %{
      provider: :mattermost,
      kind: :retrieval,
      delivery_channel_id: "room",
      url: "http://127.0.0.1:#{port}",
      token: "fixture",
      settings: %{"file_delivery" => settings}
    }
  end

  defp plan(outgoing, connection) do
    assert {:ok, snapshot} = Bridge.capability_snapshot_for_connection(JidoChatBridge, connection)
    assert {:ok, requirements} = TransportRequirements.resolve(snapshot, connection)
    assert {:ok, plan} = Attachments.build_plan(outgoing, requirements)
    plan
  end

  defp file(index, content),
    do: %Record{
      id: "file-#{index}",
      kind: :file,
      name: "file-#{index}.dat",
      content: content,
      mime_type: "application/octet-stream"
    }

  defp outgoing(files),
    do: %Outgoing{provider: :mattermost, channel_id: "room", body: "answer", attachments: files}
end
