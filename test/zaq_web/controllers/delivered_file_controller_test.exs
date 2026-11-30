defmodule ZaqWeb.DeliveredFileControllerTest do
  use ZaqWeb.ConnCase, async: true

  alias Zaq.Channels.DataSourceBridge
  alias Zaq.Channels.Materializers.DataSourceDocument
  alias Zaq.Contracts.Record
  alias Zaq.Engine.Conversations
  alias Zaq.Engine.Conversations.Message
  alias Zaq.Repo
  alias Zaq.Storage
  alias Zaq.Storage.{EntryCatalog, VolumeConfig}
  alias Zaq.TestSupport.DiskConfigFixture

  setup %{conn: conn} do
    Zaq.System.set_global_base_url("https://zaq.example.test")
    user = Zaq.AccountsFixtures.super_admin_fixture(%{must_change_password: false})
    disk = DiskConfigFixture.get_or_create!()
    {:ok, opts} = VolumeConfig.opts_for_channel_config(disk)
    volume = opts |> Keyword.fetch!(:storage_config) |> Keyword.fetch!(:default_volume)
    path = "delivered-controller-#{Ecto.UUID.generate()}/proof.txt"
    {:ok, full_path} = Storage.resolve_path(volume, path, opts)
    File.mkdir_p!(Path.dirname(full_path))
    File.write!(full_path, "Exact download bytes")
    on_exit(fn -> File.rm_rf!(Path.dirname(full_path)) end)
    {:ok, entry} = EntryCatalog.ensure(volume, path, "file")

    {:ok, %{record: record}} =
      DataSourceBridge.get_file(
        "disk",
        %{"file_id" => entry.id, "config_id" => to_string(disk.id)},
        %{skip_permissions: true}
      )

    descriptor =
      record |> DataSourceDocument.with_source_metadata() |> Record.attachment_metadata()

    {:ok, conversation} =
      Conversations.create_conversation(%{channel_type: "bo", user_id: user.id})

    {:ok, message} =
      Conversations.add_message(conversation, %{role: "assistant", content: "File"})

    {:ok, message} =
      message |> Message.canonical_changeset(%{attachments: [descriptor]}) |> Repo.update()

    %{
      conn: init_test_session(conn, %{user_id: user.id}),
      user: user,
      message: message,
      conversation: conversation,
      path: "/bo/delivered-files/#{conversation.id}/#{message.id}/0"
    }
  end

  test "authenticated owner receives exact bytes with safe download headers", ctx do
    conn = get(ctx.conn, ctx.path)
    assert response(conn, 200) == "Exact download bytes"
    assert get_resp_header(conn, "cache-control") == ["private, no-store"]
    assert get_resp_header(conn, "x-content-type-options") == ["nosniff"]
    assert [disposition] = get_resp_header(conn, "content-disposition")
    assert disposition =~ "attachment;"
    assert [mime] = get_resp_header(conn, "content-type")
    assert mime =~ "text/plain"
  end

  test "URL possession does not authorize another user or anonymous client", ctx do
    other = Zaq.AccountsFixtures.user_fixture(%{must_change_password: false})

    assert response(get(init_test_session(build_conn(), %{user_id: other.id}), ctx.path), 404) ==
             "File unavailable"

    assert redirected_to(get(build_conn(), ctx.path)) == "/bo/login"
  end

  test "forged message and index are unavailable without exposing a locator", ctx do
    for suffix <- ["#{Ecto.UUID.generate()}/0", "#{ctx.message.id}/-1", "#{ctx.message.id}/128"] do
      conn = get(ctx.conn, "/bo/delivered-files/#{ctx.conversation.id}/#{suffix}")
      assert response(conn, 404) == "File unavailable"
      assert get_resp_header(conn, "content-disposition") == []
    end
  end
end
