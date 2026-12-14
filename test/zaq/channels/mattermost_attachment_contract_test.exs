defmodule Zaq.Channels.MattermostAttachmentContractTest do
  use ExUnit.Case, async: true

  alias Jido.Chat.{Adapter, FileUpload}
  alias Jido.Chat.Mattermost.Adapter, as: Mattermost
  alias Zaq.TestSupport.OpenAIStub

  test "published adapter prepares exact multipart bytes, uploads and publishes provider IDs once" do
    owner = self()

    handler = fn conn, body ->
      assert Plug.Conn.get_req_header(conn, "authorization") == ["Bearer contract-token"]
      send(owner, {:mattermost_wire, conn.method, conn.request_path, body})

      case {conn.method, conn.request_path} do
        {"POST", "/api/v4/files"} ->
          {201, %{file_infos: [%{id: "provider-file", name: "proof.txt", size: 5}]}}

        {"POST", "/api/v4/posts"} ->
          assert Jason.decode!(body) == %{
                   "channel_id" => "room",
                   "message" => "Answer",
                   "root_id" => "thread",
                   "file_ids" => ["provider-file"]
                 }

          {201,
           %{
             id: "provider-post",
             channel_id: "room",
             message: "Answer",
             root_id: "thread",
             file_ids: ["provider-file"]
           }}

        {"PUT", "/api/v4/posts/provider-post"} ->
          assert Jason.decode!(body)["file_ids"] == ["provider-file"]

          {200,
           %{
             id: "provider-post",
             channel_id: "room",
             message: "Edited",
             file_ids: ["provider-file"]
           }}
      end
    end

    {_pid, endpoint} = OpenAIStub.start!(handler, self())

    opts = [
      url: String.trim_trailing(endpoint, "/v1"),
      token: "contract-token",
      thread_id: "thread",
      max_file_size: 100
    ]

    files = [FileUpload.new(%{data: "proof", filename: "proof.txt", media_type: "text/plain"})]
    assert :ok = Adapter.validate_capabilities(Mattermost)

    assert {:ok, %{max_files_per_post: 10, max_file_size: 100}} =
             Mattermost.file_requirements(opts)

    assert {:ok, prepared} = Mattermost.prepare_upload("room", files, opts)
    assert prepared.size_bytes == byte_size(prepared.body)
    refute_received {:mattermost_wire, _, _, _}

    assert {:ok, %{files: [%{id: "provider-file"}]}} =
             Mattermost.upload_prepared(prepared, opts)

    assert_receive {:mattermost_wire, "POST", "/api/v4/files", body}
    assert body == prepared.body

    assert {:ok, %{external_message_id: "provider-post"}} =
             Adapter.send_message(
               Mattermost,
               "room",
               "Answer",
               Keyword.put(opts, :uploaded_files, [%{id: "provider-file"}])
             )

    assert {:ok, %{external_message_id: "provider-post"}} =
             Mattermost.edit_message(
               "room",
               "provider-post",
               "Edited",
               Keyword.put(opts, :uploaded_files, [%{id: "provider-file"}])
             )

    assert_receive {:mattermost_wire, "POST", "/api/v4/posts", _}
    assert_receive {:mattermost_wire, "PUT", "/api/v4/posts/provider-post", _}
    refute_received {:mattermost_wire, _, _, _}
  end

  test "incomplete upload fails closed and never publishes or retries" do
    handler = fn _conn, _body ->
      {201, %{file_infos: [%{id: "only-confirmed", name: "a.txt", size: 1}]}}
    end

    {_pid, endpoint} = OpenAIStub.start!(handler, self())

    opts = [
      url: String.trim_trailing(endpoint, "/v1"),
      token: "contract-token",
      max_file_size: 100,
      partial_upload_facts: true
    ]

    files =
      Enum.map(
        ~w(a.txt b.txt),
        &FileUpload.new(%{data: "x", filename: &1, media_type: "text/plain"})
      )

    assert {:ok, prepared} = Mattermost.prepare_upload("room", files, opts)
    assert {:error, _} = Mattermost.upload_prepared(prepared, opts)
    assert_receive {:openai_request, "POST", "/api/v4/files", _, _}
    refute_received {:openai_request, _, _, _, _}
  end
end
