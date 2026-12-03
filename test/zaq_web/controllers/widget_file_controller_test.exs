defmodule ZaqWeb.WidgetFileControllerTest do
  use ZaqWeb.ConnCase, async: false

  alias WebWidget.Integration.{BindingStore, SignedIdentity}
  alias WebWidget.Runtime
  alias Zaq.Accounts.People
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

    path = "/channels/widget/#{widget.id}/files/#{binding.conversation_id}/#{stored.message_id}/0"

    %{
      widget: widget,
      entry_id: entry.id,
      proof: proof,
      page_id: page_id,
      path: path,
      root: root,
      folder: folder,
      spec: spec,
      runtime_config: runtime_config,
      conversation_id: binding.conversation_id,
      message_id: stored.message_id,
      binding: binding,
      prepared: prepared,
      person: person,
      disk: disk,
      volume: volume,
      namespace: namespace,
      record: record
    }
  end

  test "native selected Records generate a shared plan, execute WebBridge, restore cards and download the exact answer file",
       ctx do
    alias Zaq.Channels.Web.{Command, Context, Delivery}
    alias Zaq.Engine.Conversations.Message
    alias Zaq.TestSupport.{IntegrationAgent, MultiAgentOpenAIStub, OpenAIStub}

    handler = fn _conn, body ->
      request = MultiAgentOpenAIStub.decode_request!(body)
      results = MultiAgentOpenAIStub.tool_results(request)

      data =
        case length(results) do
          0 ->
            MultiAgentOpenAIStub.tool_call_sse(
              "list_documents",
              %{
                provider: "disk",
                config_id: to_string(ctx.disk.id),
                path: "#{ctx.volume}/#{ctx.namespace}"
              },
              call_id: "list"
            )

          1 ->
            [listing] = results
            assert listing.output["ok"]
            [file] = listing.output["result"]["records"]

            MultiAgentOpenAIStub.tool_call_sse(
              "attach_documents",
              %{operation: "add", records: [file]},
              call_id: "attach"
            )

          2 ->
            assert Enum.all?(results, & &1.output["ok"])
            MultiAgentOpenAIStub.text_sse("Attached proof.txt.", "gpt-4.1-mini")
        end

      {200, data}
    end

    {child, endpoint} = OpenAIStub.server(handler, self())
    start_supervised!(child)

    agent =
      IntegrationAgent.create!(
        endpoint,
        ctx.namespace,
        "Attach the requested file.",
        ~w(data_source.list_documents data_source.attach_document)
      )

    outgoing =
      Zaq.Agent.Executor.run(%{ctx.prepared | content: "Attach proof.txt.", person: ctx.person},
        agent_id: to_string(agent.id),
        scope: ctx.namespace
      )

    assert [%Record{name: "proof.txt", content: nil}] = outgoing.attachments
    refute outgoing.metadata.error

    {:ok, finalized} =
      Conversations.finalize_incoming(
        ctx.binding.user_message_id,
        ctx.binding.finalization_token,
        %{answer: outgoing.body, error: false},
        actor: %{person: ctx.person}
      )

    answer_id = finalized.assistant_message_id
    topic = "web-plan:#{Ecto.UUID.generate()}"
    Phoenix.PubSub.subscribe(Zaq.PubSub, topic)

    {:ok, delivery} =
      Delivery.new(%{
        consumer: :widget,
        protocol_version: 2,
        topic: topic,
        channel_config_id: ctx.widget.id,
        conversation_id: ctx.conversation_id,
        events: %{
          message_complete: "response.message.complete",
          typing: "response.typing",
          message_create: "response.message.create"
        }
      })

    outgoing = %{
      outgoing
      | metadata:
          Map.merge(outgoing.metadata, %{
            request_id: "native-card",
            user_message_id: ctx.binding.user_message_id,
            assistant_message_id: answer_id,
            persisted_assistant_message_id: answer_id,
            conversation_id: ctx.conversation_id
          }),
        routing_context: %{
          outgoing.routing_context
          | attributes: %{"web_delivery" => Delivery.reference(delivery)}
        }
    }

    event =
      Zaq.Event.new(outgoing, :channels,
        actor: %{person: %{id: ctx.person.id}},
        opts: [action: :deliver_outgoing]
      )

    traced_delivery(fn ->
      result = Zaq.NodeRouter.dispatch(event).response
      assert {:ok, %{attachment_delivery: :source_references, message_id: ^answer_id}} = result
    end)

    assert_receive {:web_response, "response.message.complete", response}
    assert [public] = response.payload.attachments
    assert public["message_id"] == answer_id
    assert public["attachment_index"] == 0
    assert public["downloadable"]
    refute Jason.encode!(public) =~ "materialization"
    refute Map.has_key?(public, "attributes")

    assert [%{"name" => "proof.txt", "attributes" => %{"materialization_source" => _}}] =
             Repo.get!(Message, answer_id).attachments

    {:ok, command} =
      Command.new(%{
        request_id: "reload",
        type: :conversation_history,
        conversation_id: ctx.conversation_id
      })

    {:ok, context} =
      Context.new(nil, consumer: :widget, channel_config_id: ctx.widget.id, sender_id: "reader")

    history = WebBridge.from_adapter(ctx.widget, command, context: context)
    restored = Enum.find(history.payload.messages, &(&1.message_id == answer_id))
    assert restored.attachments == [public]
    path = "/channels/widget/#{ctx.widget.id}/files/#{ctx.conversation_id}/#{answer_id}/0"
    assert response(download(ctx, %{}, path), 200) == "Exact source bytes ü"
    stored = Repo.get!(Message, answer_id)
    stored_part = stored.metadata["delivery_part"]

    receipt = %{
      confirmation: :confirmed,
      message_id: answer_id,
      attachment_delivery: :source_references,
      attachments: stored.attachments,
      delivery_part: %{
        attempt_id: stored_part["attempt_id"],
        group_id: stored_part["group_id"],
        primary?: true
      }
    }

    confirmation =
      Zaq.Event.new(%{receipt: receipt, outgoing: outgoing}, :engine,
        actor: %{person: %{id: ctx.person.id}},
        opts: [action: :record_delivery_confirmation, confidential: true]
      )

    for _ <- 1..2 do
      assert {:ok, %{history_capture: :stored}} = Zaq.NodeRouter.dispatch(confirmation).response
    end

    changed =
      put_in(confirmation.request.receipt.attachments, [
        %{"kind" => "file", "name" => "other.txt"}
      ])

    assert {:ok, %{history_capture: :unavailable}} = Zaq.NodeRouter.dispatch(changed).response
    assert Repo.get!(Message, answer_id).attachments == stored.attachments
    refute_received {:web_response, "response.message.complete", _}
  end

  test "widget references are durable before the live card without post-publication confirmation",
       ctx do
    {outgoing, event} = reference_delivery(ctx)

    Mox.stub(Zaq.NodeRouterMock, :dispatch, fn event ->
      if event.opts[:action] == :record_delivery_confirmation,
        do: %{event | response: {:error, :storage_unavailable}},
        else: Zaq.NodeRouter.dispatch(event)
    end)

    event = %{event | opts: event.opts ++ [delivery_node_router: Zaq.NodeRouterMock]}
    assert {:ok, _} = Zaq.NodeRouter.dispatch(event).response

    assert_receive {:web_response, "response.message.complete",
                    %{payload: %{attachments: [card]}}}

    assert card["downloadable"]
    answer_id = outgoing.metadata.assistant_message_id
    stored = Repo.get!(Zaq.Engine.Conversations.Message, answer_id)
    assert [_] = stored.attachments
    refute stored.metadata["delivery_confirmation"]
    path = "/channels/widget/#{ctx.widget.id}/files/#{ctx.conversation_id}/#{answer_id}/0"
    assert response(download(ctx, %{}, path), 200) == "Exact source bytes ü"
  end

  test "widget storage failure suppresses cards and retries preserve exact source and descriptors",
       ctx do
    {outgoing, event} = reference_delivery(ctx)

    Mox.stub(Zaq.NodeRouterMock, :dispatch, fn event ->
      %{event | response: {:error, :storage_unavailable}}
    end)

    blocked = %{event | opts: event.opts ++ [delivery_node_router: Zaq.NodeRouterMock]}
    assert {:error, %{reason: :content_unavailable}} = Zaq.NodeRouter.dispatch(blocked).response
    refute_received {:web_response, "response.message.complete", _}

    assert Repo.get!(Zaq.Engine.Conversations.Message, outgoing.metadata.assistant_message_id).attachments ==
             []

    for _ <- 1..2 do
      assert {:ok, _} = Zaq.NodeRouter.dispatch(event).response
      assert_receive {:web_response, "response.message.complete", %{payload: %{attachments: [_]}}}

      assert [_] =
               Repo.get!(Zaq.Engine.Conversations.Message, outgoing.metadata.assistant_message_id).attachments
    end
  end

  test "widget readiness rejects absent or unrelated actors and mismatched answer bindings",
       ctx do
    {outgoing, event} = reference_delivery(ctx)
    {:ok, other} = People.create_person(%{"full_name" => "Other"})
    bad_input = put_in(event.request.metadata.user_message_id, Ecto.UUID.generate())

    reference = %{
      message_id: outgoing.metadata.assistant_message_id,
      attachments: [
        ctx.record |> DataSourceDocument.with_source_metadata() |> Record.attachment_metadata()
      ],
      attachment_delivery: :source_references,
      delivery_part: %{attempt_id: Ecto.UUID.generate(), group_id: 0, primary?: true}
    }

    for rejected <- [
          %{event | actor: nil},
          %{event | actor: %{person: %{id: other.id}}},
          bad_input
        ] do
      preparation =
        Zaq.Event.new(%{outgoing: rejected.request, reference: reference}, :engine,
          actor: rejected.actor,
          opts: [action: :prepare_delivery_references, confidential: true]
        )

      assert {:error, _} = Zaq.NodeRouter.dispatch(preparation).response
      refute_received {:web_response, "response.message.complete", _}

      assert Repo.get!(Zaq.Engine.Conversations.Message, outgoing.metadata.assistant_message_id).attachments ==
               []
    end

    assert {:ok, _} = Zaq.NodeRouter.dispatch(event).response
    assert_receive {:web_response, "response.message.complete", _}
    answer = Repo.get!(Zaq.Engine.Conversations.Message, outgoing.metadata.assistant_message_id)

    reference = %{
      message_id: answer.id,
      attachments: [Map.put(hd(answer.attachments), "name", "conflict.txt")],
      attachment_delivery: :source_references,
      delivery_part: %{attempt_id: Ecto.UUID.generate(), group_id: 0, primary?: true}
    }

    preparation =
      Zaq.Event.new(%{outgoing: outgoing, reference: reference}, :engine,
        actor: event.actor,
        opts: [action: :prepare_delivery_references, confidential: true]
      )

    assert {:error, :conflicting_delivery_confirmation} =
             Zaq.NodeRouter.dispatch(preparation).response

    assert {:error, :confidential_event_required} =
             Zaq.NodeRouter.dispatch(%{
               preparation
               | opts: [action: :prepare_delivery_references]
             }).response

    assert Repo.get!(Zaq.Engine.Conversations.Message, answer.id).attachments ==
             answer.attachments

    refute_received {:web_response, "response.message.complete", _}
  end

  test "widget publication failure preserves saved references without claiming confirmation",
       ctx do
    {outgoing, event} = reference_delivery(ctx)
    broken = put_in(event.request.routing_context.attributes, %{})
    assert {:error, _} = Zaq.NodeRouter.dispatch(broken).response
    saved = Repo.get!(Zaq.Engine.Conversations.Message, outgoing.metadata.assistant_message_id)
    assert [_] = saved.attachments
    refute saved.metadata["delivery_confirmation"]
    refute_received {:web_response, "response.message.complete", _}
    assert {:ok, _} = Zaq.NodeRouter.dispatch(event).response
    assert_receive {:web_response, "response.message.complete", _}
    assert Repo.get!(Zaq.Engine.Conversations.Message, saved.id).attachments == saved.attachments
  end

  defp reference_delivery(ctx) do
    alias Zaq.Channels.Web.Delivery
    alias Zaq.Engine.Messages.Outgoing

    {:ok, final} =
      Conversations.finalize_incoming(
        ctx.binding.user_message_id,
        ctx.binding.finalization_token,
        %{answer: "File", error: false},
        actor: %{person: ctx.person}
      )

    topic = "widget-reference-order:#{Ecto.UUID.generate()}"
    Phoenix.PubSub.subscribe(Zaq.PubSub, topic)

    {:ok, delivery} =
      Delivery.new(%{
        consumer: :widget,
        protocol_version: 2,
        topic: topic,
        channel_config_id: ctx.widget.id,
        conversation_id: ctx.conversation_id,
        events: %{
          message_complete: "response.message.complete",
          typing: "response.typing",
          message_create: "response.message.create"
        }
      })

    outgoing =
      Outgoing.from_pipeline_result(ctx.prepared, %{answer: "File", attachments: [ctx.record]})

    outgoing = %{
      outgoing
      | metadata: %{
          request_id: Ecto.UUID.generate(),
          conversation_id: ctx.conversation_id,
          user_message_id: ctx.binding.user_message_id,
          assistant_message_id: final.assistant_message_id,
          persisted_assistant_message_id: final.assistant_message_id
        },
        routing_context: %{
          outgoing.routing_context
          | attributes: %{"web_delivery" => Delivery.reference(delivery)}
        }
    }

    {outgoing,
     Zaq.Event.new(outgoing, :channels,
       actor: %{person: %{id: ctx.person.id}},
       opts: [action: :deliver_outgoing]
     )}
  end

  test "revoked selected source is not acquired or published as an attachment", ctx do
    alias Zaq.Channels.Delivery.{Attachments, Executor}
    alias Zaq.Channels.TransportRequirements
    alias Zaq.Channels.Web.Delivery
    alias Zaq.Engine.Messages.Outgoing
    {:ok, _} = Storage.replace_document_grants(ctx.folder.id, [], skip_permissions: true)
    topic = "denied-file:#{Ecto.UUID.generate()}"
    Phoenix.PubSub.subscribe(Zaq.PubSub, topic)
    delivery = Delivery.bo(topic)

    outgoing = %Outgoing{
      provider: :web,
      channel_id: "bo",
      body: "File selected",
      attachments: [ctx.record],
      metadata: %{request_id: "denied", assistant_message_id: ctx.message_id},
      routing_context: %Zaq.Engine.Messages.Incoming.RoutingContext{
        attributes: %{"web_delivery" => Delivery.reference(delivery)}
      }
    }

    {:ok, snapshot} = WebBridge.capability_snapshot(%{provider: :web})

    {:ok, requirements} =
      TransportRequirements.resolve(snapshot, %{kind: :retrieval, settings: %{}})

    {:ok, plan} = Attachments.build_plan(outgoing, requirements)

    assert {:ok, result} =
             Executor.execute(outgoing, plan, WebBridge, %{},
               context: %{actor: %{person: ctx.person}}
             )

    assert [%{attachment_refs: [0]}] = result.failures
    assert [%{delivered_attachment_refs: []}] = result.steps
    assert_receive {:web_response, :pipeline_result, response}
    refute Map.has_key?(response.payload, :attachments)
    refute_received {:web_response, :pipeline_result, _}
  end

  defp traced_delivery(fun) do
    owner = self()
    collector = spawn(fn -> collect_delivery_calls(owner) end)
    session = :trace.session_create(:undefined, collector, [])

    functions = [
      {Zaq.Channels.Delivery.Attachments, :build_plan, 3},
      {Zaq.Channels.WebBridge, :execute_delivery_step, 3}
    ]

    for function <- functions, do: :trace.function(session, function, true, [:local])
    :trace.process(session, self(), true, [:call, :set_on_spawn])
    :trace.process(session, Process.whereis(Zaq.TaskSupervisor), true, [:call, :set_on_spawn])

    try do
      fun.()
      for function <- functions, do: assert_receive({:delivery_call, ^function}, 2_000)
    after
      :trace.session_destroy(session)
      Process.exit(collector, :kill)
    end
  end

  defp collect_delivery_calls(owner) do
    receive do
      {:trace, _, :call, {module, name, args}} ->
        send(owner, {:delivery_call, {module, name, length(args)}})
        collect_delivery_calls(owner)
    end
  end

  test "widget-owned POST streams exact binary bytes through real session, WebBridge and source authorization",
       ctx do
    conn = download(ctx)
    assert response(conn, 200) == "Exact source bytes ü"
    assert get_resp_header(conn, "content-type") == ["text/plain"]
    assert get_resp_header(conn, "cache-control") == ["private, no-store"]
    assert get_resp_header(conn, "x-content-type-options") == ["nosniff"]
    assert [disposition] = get_resp_header(conn, "content-disposition")
    assert disposition =~ "proof.txt"
    assert disposition =~ "attachment;"
    assert get_resp_header(conn, "set-cookie") == []
  end

  test "preview reuses the authorized POST and permits only its nested same-origin error/content frame",
       ctx do
    conn = download(ctx, %{"preview" => "1", "content_type" => "text/html"})
    assert response(conn, 200) == "Exact source bytes ü"
    assert get_resp_header(conn, "content-type") == ["text/plain"]
    assert [disposition] = get_resp_header(conn, "content-disposition")
    assert disposition =~ "inline;"
    assert [csp] = get_resp_header(conn, "content-security-policy")
    assert csp =~ "frame-ancestors 'self' https://parent.example"
    assert {:ok, _} = Storage.replace_document_grants(ctx.folder.id, [], skip_permissions: true)
    denied = download(ctx, %{"preview" => "1"})
    assert response(denied, 404) =~ "File unavailable"
    assert get_resp_header(denied, "content-disposition") == []
  end

  test "URL possession, missing credentials, forged token and wrong page are refused before source reads",
       ctx do
    File.rm_rf!(ctx.root)

    for fields <- [%{"token" => nil}, %{"token" => "invalid"}, %{"page_id" => "wrong-page"}] do
      conn = download(ctx, fields)
      assert response(conn, 403) =~ "File unavailable"
      assert get_resp_header(conn, "content-disposition") == []
    end
  end

  test "download bytes remain binary without text or JSON conversion", ctx do
    File.write!(Path.join(ctx.root, "proof.txt"), <<0, 255, 10>>)
    assert response(download(ctx), 200) == <<0, 255, 10>>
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

    assert response(download(ctx, %{"token" => expired}), 403) =~ "File unavailable"

    assert {:ok, _, true} =
             BindingStore.revoke_user(
               "parent",
               ctx.widget.id,
               "reader",
               Ecto.UUID.generate(),
               now,
               now
             )

    assert response(download(ctx), 403) =~ "File unavailable"
  end

  test "foreign sender, widget, conversation, message and index cannot select a file", ctx do
    {:ok, proof} =
      SignedIdentity.sign(ctx.runtime_config.token, ctx.widget.id, %{user_id: "someone-else"},
        issuer: "parent",
        audience: "widget"
      )

    assert response(download(ctx, %{"token" => proof, "page_id" => Ecto.UUID.generate()}), 404) =~
             "File unavailable"

    for path <- [
          String.replace(ctx.path, "/#{ctx.widget.id}/", "/#{ctx.widget.id + 100_000}/"),
          String.replace(ctx.path, ctx.conversation_id, Ecto.UUID.generate()),
          String.replace(ctx.path, ctx.message_id, Ecto.UUID.generate()),
          String.replace_suffix(ctx.path, "/0", "/1"),
          String.replace_suffix(ctx.path, "/0", "/-1")
        ] do
      conn = download(ctx, %{}, path)
      assert conn.status in [403, 404]
      assert get_resp_header(conn, "content-disposition") == []
    end
  end

  test "source revocation and deletion are enforced on each request", ctx do
    assert {:ok, _} = Storage.replace_document_grants(ctx.folder.id, [], skip_permissions: true)
    assert response(download(ctx), 404) =~ "File unavailable"
    File.rm_rf!(ctx.root)
    assert response(download(ctx), 404) =~ "File unavailable"
  end

  test "history restores only message-bound references without ZAQ URLs or source capabilities",
       ctx do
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
    assert descriptor["message_id"] == ctx.message_id
    assert descriptor["attachment_index"] == 0
    assert descriptor["downloadable"]
    refute Map.has_key?(descriptor, "download_url")
    refute Jason.encode!(descriptor) =~ "materialization"
    refute Map.has_key?(descriptor, "attributes")
  end

  test "runtime key replacement refuses previous authorization", ctx do
    stop_supervised!(ctx.spec.id)
    config = %{ctx.runtime_config | token: String.duplicate("replacement-key", 4)}
    {:ok, {spec, []}} = WebBridge.build_runtime_specs(config)
    start_supervised!(spec)
    assert response(download(ctx), 403) =~ "File unavailable"
  end

  test "browser query parameters cannot supply actor, source, credentials or permission bypass",
       ctx do
    query =
      "?sender_id=someone-else&skip_permissions=true&file_id=private&provider=disk&token=forged"

    assert response(download(ctx, %{}, ctx.path <> query), 200) == "Exact source bytes ü"
    assert {:ok, _} = Storage.replace_document_grants(ctx.folder.id, [], skip_permissions: true)
    assert response(download(ctx, %{}, ctx.path <> query), 404) =~ "File unavailable"

    assert response(download(ctx, %{"token" => nil}, ctx.path <> query), 403) =~
             "File unavailable"
  end

  test "the source stream boundary requires a confidential event", ctx do
    event =
      Zaq.Event.new(
        %{
          file_id: ctx.entry_id,
          delivery: %{prefer_stream: true, sink: %{owner: self(), reference: make_ref()}}
        },
        :storage,
        opts: [action: :materialize_document]
      )

    assert %{response: {:error, :confidential_event_required}} = Zaq.NodeRouter.dispatch(event)
  end

  test "new transport requires scoped cookie, CSRF and exact iframe origin instead of CORS",
       ctx do
    assert response(download(ctx, %{}, ctx.path, "https://foreign.example"), 403) =~
             "File unavailable"

    assert_raise Plug.CSRFProtection.InvalidCSRFTokenError, fn ->
      download(ctx, %{"_csrf_token" => "forged"})
    end

    assert_raise Plug.CSRFProtection.InvalidCSRFTokenError, fn ->
      download(ctx, %{"_csrf_token" => nil})
    end

    conn =
      post(build_conn(), "https://www.example.com" <> ctx.path, %{
        "token" => ctx.proof,
        "page_id" => ctx.page_id
      })

    assert conn.status in [403, 409]
    assert get_resp_header(conn, "access-control-allow-origin") == []
  end

  test "PR20 dedicated ZAQ file routes are absent", ctx do
    for method <- ["GET", "OPTIONS"] do
      assert Phoenix.Router.route_info(
               ZaqWeb.Router,
               method,
               "/channels/widget-files/#{ctx.widget.id}/#{ctx.conversation_id}/#{ctx.message_id}/0",
               "localhost"
             ) == :error
    end
  end

  test "same-person tabs receive independent HTTP bytes without file events on shared chat PubSub",
       ctx do
    {:ok, session} = Runtime.authenticate(to_string(ctx.widget.id), ctx.proof, ctx.page_id)

    {:ok, _, bound} =
      Runtime.initialize(
        %{
          type: "widget.init",
          request_id: "download-isolation",
          conversation_id: ctx.conversation_id
        },
        session
      )

    assert {:ok, _} = Runtime.subscribe(bound)

    {:ok, second_proof} =
      SignedIdentity.sign(ctx.runtime_config.token, ctx.widget.id, %{user_id: "reader"},
        issuer: "parent",
        audience: "widget"
      )

    first = Task.async(fn -> response(download(ctx), 200) end)

    second =
      Task.async(fn ->
        response(
          download(ctx, %{"token" => second_proof, "page_id" => Ecto.UUID.generate()}),
          200
        )
      end)

    assert Task.await(first) == "Exact source bytes ü"
    assert Task.await(second) == "Exact source bytes ü"
    refute_received {:web_widget_response, _}
    refute_received {:web_attachment_stream, _, _, _}
  end

  defp download(ctx, fields \\ %{}, path \\ nil, origin \\ "https://www.example.com") do
    page = get(build_conn(), "https://www.example.com/channels/widget/#{ctx.widget.id}/session")
    csrf = json_response(page, 200)["csrf_token"]

    body =
      Map.merge(%{"token" => ctx.proof, "page_id" => ctx.page_id, "_csrf_token" => csrf}, fields)

    page
    |> recycle()
    |> put_req_header("origin", origin)
    |> put_private(:plug_skip_csrf_protection, false)
    |> post("https://www.example.com" <> (path || ctx.path), body)
  end

  defp await_clock_after(cutoff) do
    if System.system_time(:second) <= cutoff do
      receive do
      after
        10 -> await_clock_after(cutoff)
      end
    end
  end
end
