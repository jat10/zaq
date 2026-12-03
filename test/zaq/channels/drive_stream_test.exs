defmodule Zaq.Channels.DriveStreamTest do
  use Zaq.DataCase, async: false

  alias Zaq.Channels.Materializers.DataSourceDocument
  alias Zaq.Engine.{ChannelConfig, Connect}
  alias Zaq.Materialization

  setup {Req.Test, :verify_on_exit!}

  setup do
    previous = Application.fetch_env(:jido_connect_google, :google_req_options)
    Application.put_env(:jido_connect_google, :google_req_options, plug: {Req.Test, __MODULE__})

    on_exit(fn ->
      case previous do
        {:ok, value} -> Application.put_env(:jido_connect_google, :google_req_options, value)
        :error -> Application.delete_env(:jido_connect_google, :google_req_options)
      end
    end)

    {:ok, credential} =
      Connect.create_credential(%{
        name: "stream-#{Ecto.UUID.generate()}",
        provider: "google_drive",
        auth_kind: "oauth2",
        request_format: "bearer",
        user_level: false,
        metadata: %{},
        client_id: "stream-client",
        client_secret: "test-secret",
        scopes: ["https://www.googleapis.com/auth/drive.readonly"]
      })

    config =
      %ChannelConfig{}
      |> ChannelConfig.changeset(%{
        name: "Drive stream",
        provider: "google_drive",
        kind: "data_source",
        enabled: true,
        settings: %{"connect" => %{"credential_id" => to_string(credential.id)}}
      })
      |> Repo.insert!()

    {:ok, _} =
      Connect.issue_grant(%{
        credential_id: credential.id,
        auth_kind: "oauth2",
        resource_type: "data_source",
        resource_id: config.id,
        owner_type: "org",
        owner_id: nil,
        request_format: "bearer",
        metadata: %{"auth_profile_id" => "user"},
        status: "active",
        access_token: "stream-token",
        refresh_token: "refresh-token",
        scopes: ["https://www.googleapis.com/auth/drive.readonly"]
      })

    %{config: config, tasks: start_supervised!(Task.Supervisor)}
  end

  test "real signed source, Channels, credential lease, Catalog and provider stream preserve binary bytes",
       ctx do
    bytes = <<0, 255, 10, 200>>

    Req.Test.stub(__MODULE__, fn conn ->
      assert Plug.Conn.get_req_header(conn, "authorization") == ["Bearer stream-token"]

      if conn.query_params["alt"] == "media" do
        conn
        |> Plug.Conn.put_resp_header("content-type", "application/octet-stream")
        |> Plug.Conn.resp(200, bytes)
      else
        Req.Test.json(conn, %{
          "id" => "source",
          "name" => "source.bin",
          "mimeType" => "application/octet-stream",
          "permissions" => []
        })
      end
    end)

    assert {metadata, ^bytes} = run_stream(ctx, %{})
    assert metadata.filename == "source.bin"
    assert metadata.content_type == "application/octet-stream"
  end

  test "empty Workspace export keeps representation MIME over native source metadata", ctx do
    Req.Test.stub(__MODULE__, fn conn ->
      if String.ends_with?(conn.request_path, "/export") do
        assert conn.query_params["mimeType"] == "application/pdf"
        Plug.Conn.resp(conn, 200, "")
      else
        Req.Test.json(conn, %{
          "id" => "source",
          "name" => "Native document",
          "mimeType" => "application/vnd.google-apps.document",
          "permissions" => []
        })
      end
    end)

    assert {metadata, ""} = run_stream(ctx, %{"export_mime_type" => "application/pdf"})
    assert metadata.filename == "Native document"
    assert metadata.content_type == "application/pdf"
  end

  test "missing representation header falls back to authorized source MIME", ctx do
    Req.Test.stub(__MODULE__, fn conn ->
      if conn.query_params["alt"] == "media",
        do: Plug.Conn.resp(conn, 200, "body"),
        else:
          Req.Test.json(conn, %{
            "id" => "source",
            "name" => "note",
            "mimeType" => "text/plain",
            "permissions" => []
          })
    end)

    assert {%{content_type: "text/plain"}, "body"} = run_stream(ctx, %{})
  end

  test "configured export default retains PDF MIME without response headers, including empty exports",
       ctx do
    native = "application/vnd.google-apps.document"

    connect =
      Map.put(ctx.config.settings["connect"], "export_defaults_by_native_mime", %{
        native => "application/pdf"
      })

    ctx.config
    |> Ecto.Changeset.change(settings: Map.put(ctx.config.settings, "connect", connect))
    |> Repo.update!()

    for bytes <- ["", "%PDF-export"] do
      Req.Test.stub(__MODULE__, fn conn ->
        if String.ends_with?(conn.request_path, "/export") do
          assert conn.query_params["mimeType"] == "application/pdf"
          Plug.Conn.resp(conn, 200, bytes)
        else
          Req.Test.json(conn, %{
            "id" => "source",
            "name" => "Native title",
            "mimeType" => native,
            "permissions" => []
          })
        end
      end)

      assert {%{content_type: "application/pdf", filename: "Native title"}, ^bytes} =
               run_stream(ctx, %{"document_mime_type" => native})
    end
  end

  defp run_stream(ctx, options) do
    {:ok, handle} =
      DataSourceDocument.issue("google_drive", "source", %{
        "config_id" => to_string(ctx.config.id)
      })

    sink = %{owner: self(), reference: make_ref()}

    task =
      Task.Supervisor.async_nolink(ctx.tasks, fn ->
        Materialization.materialize(
          handle,
          %{skip_permissions: true},
          "File unavailable",
          options,
          %{prefer_stream: true, sink: sink}
        )
      end)

    reference = sink.reference
    assert_receive {:web_attachment_stream, ^reference, "response.attachment.started", _}

    assert_receive {:web_attachment_stream, ^reference, "response.attachment.metadata",
                    %{source: source, value: metadata}},
                   2_000

    send(source, {:web_attachment_ack, reference, self()})
    bytes = collect(reference, task, [])
    {metadata, bytes}
  end

  defp collect(reference, task, chunks) do
    receive do
      {:web_attachment_stream, ^reference, "response.attachment.chunk",
       %{source: source, value: bytes}} ->
        send(source, {:web_attachment_ack, reference, self()})
        collect(reference, task, [bytes | chunks])

      {ref, {:ok, %{delivered: true}}} when ref == task.ref ->
        Process.demonitor(task.ref, [:flush])
        chunks |> Enum.reverse() |> IO.iodata_to_binary()

      {ref, other} when ref == task.ref ->
        flunk("stream failed: #{inspect(other)}")
    after
      2_000 -> flunk("stream did not complete")
    end
  end
end
