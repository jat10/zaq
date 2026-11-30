defmodule ZaqWeb.WidgetFileControllerTest do
  use ZaqWeb.ConnCase, async: false

  alias WebWidget.Integration.{BindingStore, SignedIdentity}
  alias WebWidget.Runtime
  alias Zaq.Channels.{CommunicationBridge, DataSourceBridge, WebBridge}
  alias Zaq.Channels.Materializers.DataSourceDocument
  alias Zaq.Contracts.Record
  alias Zaq.Engine.{ChannelConfig, Conversations, HistoryIngress}
  alias Zaq.Engine.Conversations.Transcript
  alias Zaq.Engine.Messages.Incoming
  alias Zaq.People.IdentityResolver
  alias Zaq.Repo
  alias Zaq.Storage
  alias Zaq.Storage.{EntryCatalog, VolumeConfig}
  alias Zaq.TestSupport.DiskConfigFixture

  setup do
    if pid = Process.whereis(WebWidget.Supervisor) do
      :ok = DynamicSupervisor.terminate_child(Zaq.Channels.BridgeSupervisor, pid)
    end

    {:ok, [infrastructure]} =
      WebWidget.HostAdapter.infrastructure_child_specs(
        pubsub_server: Zaq.PubSub,
        scope: "/channels"
      )

    start_supervised!(infrastructure)
    Zaq.System.set_global_base_url("https://zaq.example.test")
    assert {:ok, _} = WebWidget.Configuration.fetch()

    widget =
      %ChannelConfig{}
      |> ChannelConfig.changeset(%{
        name: "File API widget",
        provider: "web_widget",
        kind: "retrieval",
        enabled: true,
        token: String.duplicate("download-test-key", 3),
        settings: %{
          "same_site" => "Lax",
          "identity_issuer" => "parent",
          "identity_audience" => "widget",
          "allowed_domains" => ["https://parent.example"]
        }
      })
      |> Repo.insert!()

    runtime_config = ChannelConfig.to_runtime_config(widget)
    {:ok, {spec, []}} = WebBridge.build_runtime_specs(runtime_config)
    start_supervised!(spec)
    await_clock_after(BindingStore.reset_cutoff_value())

    {:ok, proof} =
      SignedIdentity.sign(runtime_config.token, widget.id, %{user_id: "reader"},
        issuer: "parent",
        audience: "widget"
      )

    page_id = Ecto.UUID.generate()
    {:ok, _session} = Runtime.authenticate(to_string(widget.id), proof, page_id)
    scope = %{provider: "web_widget", channel_config_id: widget.id, sender_id: "reader"}
    {:ok, person} = IdentityResolver.resolve_channel_sender(scope)
    disk = DiskConfigFixture.get_or_create!()
    {:ok, opts} = VolumeConfig.opts_for_channel_config(disk)
    volume = opts |> Keyword.fetch!(:storage_config) |> Keyword.fetch!(:default_volume)
    namespace = "widget-file-api-#{Ecto.UUID.generate()}"
    {:ok, root} = Storage.resolve_path(volume, namespace, opts)
    File.mkdir_p!(root)
    File.write!(Path.join(root, "proof.txt"), "Exact source bytes ü")
    on_exit(fn -> File.rm_rf!(root) end)
    {:ok, folder} = EntryCatalog.ensure(volume, namespace, "directory")
    {:ok, entry} = EntryCatalog.ensure(volume, "#{namespace}/proof.txt", "file")

    {:ok, _} =
      Storage.grant_document_access(folder.id, %{person_id: person.id, access_rights: ["read"]})

    {:ok, %{record: record}} =
      DataSourceBridge.get_file(
        "disk",
        %{"file_id" => entry.id, "config_id" => to_string(disk.id)},
        %{actor: %{person: person}}
      )

    descriptor =
      record |> DataSourceDocument.with_source_metadata() |> Record.attachment_metadata()

    incoming =
      Incoming.new(%{
        provider: :web_widget,
        author_id: "reader",
        channel_id: Ecto.UUID.generate(),
        message_id: Ecto.UUID.generate(),
        content: "Question",
        routing_context: %{channel_config_id: widget.id, conversation_type: :one_to_one}
      })
      |> CommunicationBridge.put_conversation_identity()

    {:ok, prepared} = Conversations.prepare_channel_input(person, incoming, nil)
    {:ok, binding} = Conversations.admit_incoming(prepared)
    {:ok, _} = HistoryIngress.capture_resolved(prepared, person.id, :direct)

    transcript =
      Repo.get_by!(Transcript,
        provider: "web_widget",
        channel_config_id: widget.id,
        external_channel_id: prepared.channel_id,
        strategy: "direct"
      )

    {:ok, stored} =
      Conversations.append_canonical_message(
        transcript.id,
        %{role: "assistant", content: "Historical file", attachments: [descriptor]},
        %{provider: "web_widget", channel_config_id: widget.id, provenance: "historical_fixture"}
      )

    path = "/channels/widget-files/#{widget.id}/#{binding.conversation_id}/#{stored.message_id}/0"

    %{
      widget: widget,
      proof: proof,
      page_id: page_id,
      path: path,
      root: root,
      folder: folder,
      spec: spec,
      runtime_config: runtime_config,
      conversation_id: binding.conversation_id,
      message_id: stored.message_id
    }
  end

  test "ZAQ serves exact bytes through real session, WebBridge and source authorization without a BO cookie",
       ctx do
    task = Task.async(fn -> get(authenticated(ctx), ctx.path) end)
    conn = Task.await(task)
    assert response(conn, 200) == "Exact source bytes ü"
    assert get_resp_header(conn, "content-type") == ["text/plain"]
    assert get_resp_header(conn, "cache-control") == ["private, no-store"]
    assert get_resp_header(conn, "x-content-type-options") == ["nosniff"]
    assert [disposition] = get_resp_header(conn, "content-disposition")
    assert disposition =~ "proof.txt"
    assert disposition =~ "attachment;"
    assert get_resp_header(conn, "set-cookie") == []
  end

  test "URL possession, missing credentials, forged token and wrong page are refused before source reads",
       ctx do
    File.rm_rf!(ctx.root)

    for conn <- [
          build_conn(),
          authenticated(ctx) |> delete_req_header("authorization"),
          authenticated(ctx) |> put_req_header("authorization", "Bearer invalid"),
          authenticated(ctx) |> put_req_header("x-widget-page-id", "wrong-page")
        ] do
      assert response(get(conn, ctx.path), 403) == "File unavailable"
    end
  end

  test "download bytes remain binary without text or JSON conversion", ctx do
    File.write!(Path.join(ctx.root, "proof.txt"), <<0, 255, 10>>)
    assert response(get(authenticated(ctx), ctx.path), 200) == <<0, 255, 10>>
  end

  test "expired and revoked identity fails closed", ctx do
    now = System.system_time(:second)

    claims = %{
      "widget_id" => ctx.widget.id,
      "user_id" => "reader",
      "iss" => "parent",
      "aud" => "widget",
      "iat" => now - 10,
      "exp" => now - 1,
      "jti" => Ecto.UUID.generate()
    }

    {_, expired} =
      ctx.runtime_config.token
      |> JOSE.JWK.from_oct()
      |> JOSE.JWT.sign(%{"alg" => "HS256", "typ" => "JWT"}, claims)
      |> JOSE.JWS.compact()

    assert response(
             get(
               authenticated(ctx) |> put_req_header("authorization", "Bearer " <> expired),
               ctx.path
             ),
             403
           ) == "File unavailable"

    assert {:ok, _, true} =
             BindingStore.revoke_user(
               "parent",
               ctx.widget.id,
               "reader",
               Ecto.UUID.generate(),
               now,
               now
             )

    assert response(get(authenticated(ctx), ctx.path), 403) == "File unavailable"
  end

  test "foreign sender, widget, conversation, message and index cannot select a file", ctx do
    {:ok, other_proof} =
      SignedIdentity.sign(ctx.runtime_config.token, ctx.widget.id, %{user_id: "someone-else"},
        issuer: "parent",
        audience: "widget"
      )

    assert response(
             get(
               authenticated(%{ctx | proof: other_proof, page_id: Ecto.UUID.generate()}),
               ctx.path
             ),
             404
           ) == "File unavailable"

    for path <- [
          String.replace(ctx.path, "/#{ctx.widget.id}/", "/#{ctx.widget.id + 100_000}/"),
          String.replace(ctx.path, ctx.conversation_id, Ecto.UUID.generate()),
          String.replace(ctx.path, ctx.message_id, Ecto.UUID.generate()),
          String.replace_suffix(ctx.path, "/0", "/1"),
          String.replace_suffix(ctx.path, "/0", "/-1")
        ] do
      assert response(get(authenticated(ctx), path), 404) == "File unavailable"
    end
  end

  test "source revocation and deletion are enforced on each request", ctx do
    assert {:ok, _} = Storage.replace_document_grants(ctx.folder.id, [], skip_permissions: true)
    assert response(get(authenticated(ctx), ctx.path), 404) == "File unavailable"
    File.rm_rf!(ctx.root)
    assert response(get(authenticated(ctx), ctx.path), 404) == "File unavailable"
  end

  test "restored descriptors contain an absolute ZAQ URL independent of widget hosting", ctx do
    alias Zaq.Channels.Web.{Command, Context}

    {:ok, command} =
      Command.new(%{
        request_id: "history",
        type: :conversation_history,
        conversation_id: ctx.conversation_id
      })

    {:ok, context} =
      Context.new(nil, consumer: :widget, channel_config_id: ctx.widget.id, sender_id: "reader")

    response = WebBridge.from_adapter(ctx.widget, command, context: context)
    file_message = Enum.find(response.payload.messages, &(&1.message_id == ctx.message_id))
    assert [descriptor] = file_message.attachments
    assert descriptor["download_url"] == "https://zaq.example.test" <> ctx.path
    refute Jason.encode!(descriptor) =~ "materialization"
    refute Map.has_key?(descriptor, "attributes")
  end

  test "runtime key replacement refuses previous authorization", ctx do
    stop_supervised!(ctx.spec.id)
    config = %{ctx.runtime_config | token: String.duplicate("replacement-key", 4)}
    {:ok, {spec, []}} = WebBridge.build_runtime_specs(config)
    start_supervised!(spec)
    assert response(get(authenticated(ctx), ctx.path), 403) == "File unavailable"
  end

  test "browser query parameters cannot supply actor, source or permission bypass", ctx do
    query = "?sender_id=someone-else&skip_permissions=true&file_id=private&provider=disk"
    assert response(get(authenticated(ctx), ctx.path <> query), 200) == "Exact source bytes ü"
    assert {:ok, _} = Storage.replace_document_grants(ctx.folder.id, [], skip_permissions: true)
    assert response(get(authenticated(ctx), ctx.path <> query), 404) == "File unavailable"
  end

  test "attachment requests remain confidential at the Channels boundary", ctx do
    event =
      Zaq.Event.new(%{"widget_id" => to_string(ctx.widget.id), "proof" => ctx.proof}, :channels,
        opts: [action: :download_widget_attachment]
      )

    assert %{response: {:error, :confidential_event_required}} = Zaq.NodeRouter.dispatch(event)
  end

  test "separately hosted widget uses bearer-only CORS without granting cookie access", ctx do
    preflight =
      build_conn()
      |> put_req_header("origin", "https://widget.example")
      |> put_req_header("access-control-request-method", "GET")
      |> options(ctx.path)

    assert response(preflight, 204) == ""
    assert get_resp_header(preflight, "access-control-allow-origin") == ["*"]
    assert get_resp_header(preflight, "access-control-allow-credentials") == []

    conn =
      authenticated(ctx) |> put_req_header("origin", "https://widget.example") |> get(ctx.path)

    assert response(conn, 200) == "Exact source bytes ü"
    assert get_resp_header(conn, "access-control-allow-origin") == ["*"]
  end

  defp authenticated(ctx),
    do:
      build_conn()
      |> put_req_header("authorization", "Bearer " <> ctx.proof)
      |> put_req_header("x-widget-page-id", ctx.page_id)

  defp await_clock_after(cutoff) do
    if System.system_time(:second) <= cutoff do
      receive do
      after
        10 -> await_clock_after(cutoff)
      end
    end
  end
end
