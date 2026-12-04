defmodule ZaqWeb.DeliveredFileControllerTest do
  use ZaqWeb.ConnCase, async: false
  import Phoenix.LiveViewTest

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
      record: record,
      disk: disk,
      entry: entry,
      path: "/bo/chat/attachments/#{conversation.id}/#{message.id}/0"
    }
  end

  test "native BO selection executes shared reference delivery and renders live and restored cards with authenticated download",
       ctx do
    alias Zaq.Channels.Web.{Delivery, Response}
    alias Zaq.TestSupport.{IntegrationAgent, MultiAgentOpenAIStub, OpenAIStub}
    alias ZaqWeb.Chat.BridgeClient
    scope = "bo-card-#{Ecto.UUID.generate()}"

    handler = fn _conn, body ->
      request = MultiAgentOpenAIStub.decode_request!(body)
      results = MultiAgentOpenAIStub.tool_results(request)

      data =
        case length(results) do
          0 ->
            MultiAgentOpenAIStub.tool_call_sse(
              "get_document",
              %{provider: "disk", config_id: to_string(ctx.disk.id), document_id: ctx.entry.id},
              call_id: "get"
            )

          1 ->
            [result] = results
            assert result.output["ok"]
            file = result.output["result"]["record"]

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
        scope,
        "Attach the requested file.",
        ~w(data_source.get_document data_source.attach_document)
      )

    {:ok, agent} = Zaq.Agent.update_agent(agent, %{conversation_enabled: true})
    Mox.stub(Zaq.NodeRouterMock, :find_node, fn _ -> {:ok, node()} end)
    {:ok, view, _} = live(ctx.conn, "/bo/chat")
    state = :sys.get_state(view.pid).socket.assigns

    :sys.replace_state(view.pid, fn state ->
      put_in(state.socket.assigns.current_request_id, scope)
    end)

    topic = "chat:#{state.session_id}"
    Phoenix.PubSub.subscribe(Zaq.PubSub, topic)

    actor = %{
      kind: :bo_user,
      subject: to_string(ctx.user.id),
      user_id: ctx.user.id,
      provider: "bo"
    }

    result =
      BridgeClient.dispatch_message(
        %{
          request_id: scope,
          message_id: Ecto.UUID.generate(),
          content: "Attach proof.txt.",
          channel: "bo",
          timestamp: DateTime.utc_now(),
          mode: :async,
          conversation_id: ctx.conversation.id,
          author_id: to_string(ctx.user.id)
        },
        actor,
        consumer: :bo,
        capabilities: [:skip_permissions],
        delivery: Delivery.bo(topic),
        selected_agent_id: to_string(agent.id),
        history: %{conversation_id: ctx.conversation.id, user_id: ctx.user.id}
      )

    assert result not in [{:error, :dispatch_error}, {:error, :unauthorized}], inspect(result)
    refute match?({:error, _}, result), inspect(result)

    assert_receive {:web_response, :pipeline_result,
                    %Response{payload: %{attachments: [descriptor]}} = response},
                   5_000

    answer_id = response.payload.assistant_message_id
    assert descriptor["message_id"] == answer_id
    assert descriptor["downloadable"]

    assert [%{"attributes" => %{"materialization_source" => _}}] =
             await_attachments(answer_id, 200)

    :sys.get_state(view.pid)
    assert has_element?(view, "[data-testid=chat-attachment]", "proof.txt")
    path = "/bo/chat/attachments/#{ctx.conversation.id}/#{answer_id}/0"
    assert has_element?(view, "a[href='#{path}']")
    assert response(get(ctx.conn, path), 200) == "Exact download bytes"

    render_click(view, "preview_attachment", %{
      "message_id" => answer_id,
      "attachment_index" => "0"
    })

    assert has_element?(view, "#file-preview-modal", "Exact download bytes")
    render_click(view, "close_preview_modal")
    refute has_element?(view, "#file-preview-modal")

    for malformed <- [%{}, [], -1, "invalid", "128"] do
      render_click(view, "preview_attachment", %{
        "message_id" => answer_id,
        "attachment_index" => malformed
      })

      refute has_element?(view, "#file-preview-modal")
      assert has_element?(view, "[data-testid=chat-attachment]", "proof.txt")
    end

    render_click(view, "load_conversation", %{"id" => ctx.conversation.id})
    assert has_element?(view, "a[href='#{path}']")
    assert has_element?(view, "[data-testid=chat-attachment]", "proof.txt")
    refute_received {:web_response, :pipeline_result, %Response{payload: %{attachments: [_]}}}
  end

  test "preview media metadata avoids acquisition and the original route validates actual MIME before inline delivery",
       ctx do
    alias ZaqWeb.Chat.BridgeClient
    {:ok, opts} = VolumeConfig.opts_for_channel_config(ctx.disk)
    volume = opts |> Keyword.fetch!(:storage_config) |> Keyword.fetch!(:default_volume)

    for {extension, mime, allowed?} <- [
          {"pdf", "application/pdf", true},
          {"svg", "image/svg+xml", false},
          {"html", "text/html", false}
        ] do
      relative = "preview-#{Ecto.UUID.generate()}.#{extension}"
      {:ok, file_path} = Storage.resolve_path(volume, relative, opts)
      File.mkdir_p!(Path.dirname(file_path))
      File.write!(file_path, "Preview source bytes")
      on_exit(fn -> File.rm(file_path) end)
      {:ok, entry} = EntryCatalog.ensure(volume, relative, "file")

      {:ok, %{record: record}} =
        DataSourceBridge.get_file(
          "disk",
          %{"file_id" => entry.id, "config_id" => to_string(ctx.disk.id)},
          %{skip_permissions: true}
        )

      descriptor =
        record |> DataSourceDocument.with_source_metadata() |> Record.attachment_metadata()

      ctx.message |> Message.canonical_changeset(%{attachments: [descriptor]}) |> Repo.update!()

      if allowed? do
        assert {:ok, %{content: nil, content_type: ^mime}} =
                 BridgeClient.dispatch_command(
                   %{
                     type: :attachment_download,
                     request_id: Ecto.UUID.generate(),
                     conversation_id: ctx.conversation.id,
                     params: %{message_id: ctx.message.id, attachment_index: 0}
                   },
                   %{user_id: ctx.user.id},
                   consumer: :bo,
                   attachment_preview: true
                 )

        conn = get(ctx.conn, ctx.path <> "?preview=1")
        assert response(conn, 200) == "Preview source bytes"
        assert [disposition] = get_resp_header(conn, "content-disposition")
        assert disposition =~ "inline;"
        assert get_resp_header(conn, "content-type") == [mime]
        assert get_resp_header(conn, "x-content-type-options") == ["nosniff"]
      else
        conn = get(ctx.conn, ctx.path <> "?preview=1")
        assert response(conn, 403) =~ "File unavailable"
        assert get_resp_header(conn, "content-disposition") == []
      end

      normal = get(ctx.conn, ctx.path)
      assert response(normal, 200) == "Preview source bytes"
      assert [disposition] = get_resp_header(normal, "content-disposition")
      assert disposition =~ "attachment;"
    end
  end

  defp await_attachments(id, attempts) do
    attachments = Repo.get!(Message, id).attachments

    if attachments == [] and attempts > 0 do
      receive do
      after
        10 -> await_attachments(id, attempts - 1)
      end
    else
      attachments
    end
  end

  test "BO reference confirmation checks current actor and exact completed answer, and replay cannot erase or replace sources",
       ctx do
    alias Zaq.Engine.Messages.Outgoing

    {:ok, input} =
      Conversations.add_message(ctx.conversation, %{
        role: "user",
        content: "File",
        metadata: %{"execution_status" => "completed"}
      })

    {:ok, answer} =
      Conversations.add_message(ctx.conversation, %{
        role: "assistant",
        content: "File",
        metadata: %{"in_reply_to_message_id" => input.id}
      })

    outgoing = %Outgoing{
      provider: :web,
      channel_id: "bo",
      body: "File",
      metadata: %{
        conversation_id: ctx.conversation.id,
        user_message_id: input.id,
        assistant_message_id: answer.id,
        persisted_assistant_message_id: answer.id
      }
    }

    descriptor =
      ctx.record |> DataSourceDocument.with_source_metadata() |> Record.attachment_metadata()

    receipt = %{
      confirmation: :confirmed,
      attachment_delivery: :source_references,
      message_id: answer.id,
      attachments: [descriptor],
      delivery_part: %{attempt_id: Ecto.UUID.generate(), group_id: 0, primary?: true}
    }

    event =
      Zaq.Event.new(%{outgoing: outgoing, receipt: receipt}, :engine,
        actor: %{user_id: ctx.user.id},
        opts: [action: :record_delivery_confirmation, confidential: true]
      )

    other = Zaq.AccountsFixtures.user_fixture(%{must_change_password: false})

    assert {:error, :confidential_event_required} =
             Zaq.NodeRouter.dispatch(%{event | opts: [action: :record_delivery_confirmation]}).response

    for actor <- [nil, %{user_id: other.id}, %{user_id: -1}] do
      assert {:ok, %{history_capture: :unavailable}} =
               Zaq.NodeRouter.dispatch(%{event | actor: actor}).response

      assert Repo.get!(Message, answer.id).attachments == []
    end

    wrong_input = put_in(event.request.outgoing.metadata.user_message_id, Ecto.UUID.generate())
    assert {:ok, %{history_capture: :unavailable}} = Zaq.NodeRouter.dispatch(wrong_input).response

    for _ <- 1..2 do
      assert {:ok, %{history_capture: :stored}} = Zaq.NodeRouter.dispatch(event).response
    end

    changed =
      put_in(event.request.receipt.attachments, [Map.put(descriptor, "name", "changed.txt")])

    assert {:ok, %{history_capture: :unavailable}} = Zaq.NodeRouter.dispatch(changed).response

    for absent <- [nil, []] do
      Zaq.NodeRouter.dispatch(put_in(event.request.receipt.attachments, absent))
      assert Repo.get!(Message, answer.id).attachments == [descriptor]
    end

    assert {:ok, _} = Zaq.Accounts.update_user(ctx.user, %{must_change_password: true})
    assert {:ok, %{history_capture: :unavailable}} = Zaq.NodeRouter.dispatch(event).response
    assert Repo.get!(Message, answer.id).attachments == [descriptor]
  end

  test "BO reference readiness precedes publication even when confirmation storage is unavailable",
       ctx do
    {outgoing, event} = reference_delivery(ctx)

    Mox.stub(Zaq.NodeRouterMock, :dispatch, fn event ->
      if event.opts[:action] == :record_delivery_confirmation,
        do: %{event | response: {:error, :storage_unavailable}},
        else: Zaq.NodeRouter.dispatch(event)
    end)

    event = %{event | opts: event.opts ++ [delivery_node_router: Zaq.NodeRouterMock]}
    assert {:ok, _} = Zaq.NodeRouter.dispatch(event).response
    assert_receive {:web_response, :pipeline_result, %{payload: %{attachments: [card]}}}
    assert card["downloadable"]
    answer_id = outgoing.metadata.assistant_message_id
    assert [_] = Repo.get!(Message, answer_id).attachments
    path = "/bo/chat/attachments/#{ctx.conversation.id}/#{answer_id}/0"
    assert response(get(ctx.conn, path), 200) == "Exact download bytes"
  end

  test "BO failed readiness publishes no cards and a retry recovers without duplicate descriptors",
       ctx do
    {outgoing, event} = reference_delivery(ctx)

    Mox.stub(Zaq.NodeRouterMock, :dispatch, fn event ->
      %{event | response: {:ok, %{history_capture: :unavailable}}}
    end)

    blocked = %{event | opts: event.opts ++ [delivery_node_router: Zaq.NodeRouterMock]}
    assert {:error, %{reason: :content_unavailable}} = Zaq.NodeRouter.dispatch(blocked).response
    refute_received {:web_response, :pipeline_result, %{payload: %{attachments: [_ | _]}}}
    assert Repo.get!(Message, outgoing.metadata.assistant_message_id).attachments == []

    for _ <- 1..2 do
      assert {:ok, _} = Zaq.NodeRouter.dispatch(event).response
      assert_receive {:web_response, :pipeline_result, %{payload: %{attachments: [_]}}}
      assert [_] = Repo.get!(Message, outgoing.metadata.assistant_message_id).attachments
    end
  end

  test "BO references survive publication failure and remain recoverable on retry", ctx do
    {outgoing, event} = reference_delivery(ctx)
    broken = put_in(event.request.routing_context.attributes, %{})
    assert {:error, _} = Zaq.NodeRouter.dispatch(broken).response
    assert [_] = Repo.get!(Message, outgoing.metadata.assistant_message_id).attachments
    refute_received {:web_response, :pipeline_result, %{payload: %{attachments: [_ | _]}}}
    assert {:ok, _} = Zaq.NodeRouter.dispatch(event).response
    assert_receive {:web_response, :pipeline_result, %{payload: %{attachments: [_]}}}
    assert [_] = Repo.get!(Message, outgoing.metadata.assistant_message_id).attachments
  end

  test "BO readiness rejects a different publication UUID and refreshes its current actor", ctx do
    {outgoing, event} = reference_delivery(ctx)

    wrong_answer =
      put_in(event.request.metadata.persisted_assistant_message_id, Ecto.UUID.generate())

    other = Zaq.AccountsFixtures.user_fixture(%{must_change_password: false})

    for rejected <- [wrong_answer, %{event | actor: nil}, %{event | actor: %{user_id: other.id}}] do
      assert {:error, %{reason: :content_unavailable}} =
               Zaq.NodeRouter.dispatch(rejected).response

      assert Repo.get!(Message, outgoing.metadata.assistant_message_id).attachments == []
      refute_received {:web_response, :pipeline_result, %{payload: %{attachments: [_ | _]}}}
    end
  end

  defp reference_delivery(ctx) do
    alias Zaq.Channels.Web.Delivery
    alias Zaq.Engine.Messages.{Incoming, Outgoing}

    {:ok, input} =
      Conversations.add_message(ctx.conversation, %{
        role: "user",
        content: "File",
        metadata: %{"execution_status" => "completed"}
      })

    {:ok, answer} =
      Conversations.add_message(ctx.conversation, %{
        role: "assistant",
        content: "File",
        metadata: %{"in_reply_to_message_id" => input.id}
      })

    topic = "reference-order:#{Ecto.UUID.generate()}"
    Phoenix.PubSub.subscribe(Zaq.PubSub, topic)

    outgoing = %Outgoing{
      provider: :web,
      channel_id: "bo",
      body: "File",
      attachments: [ctx.record],
      metadata: %{
        conversation_id: ctx.conversation.id,
        user_message_id: input.id,
        assistant_message_id: answer.id,
        persisted_assistant_message_id: answer.id,
        request_id: Ecto.UUID.generate()
      },
      routing_context: %Incoming.RoutingContext{
        attributes: %{"web_delivery" => Delivery.reference(Delivery.bo(topic))}
      }
    }

    {outgoing,
     Zaq.Event.new(outgoing, :channels,
       actor: %{user_id: ctx.user.id},
       opts: [action: :deliver_outgoing, skip_permissions: true]
     )}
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
             "<p data-widget-download-error>File unavailable</p>"

    assert redirected_to(get(build_conn(), ctx.path)) == "/bo/login"
  end

  test "forged message and index are unavailable without exposing a locator", ctx do
    for suffix <- ["#{Ecto.UUID.generate()}/0", "#{ctx.message.id}/-1", "#{ctx.message.id}/128"] do
      conn = get(ctx.conn, "/bo/chat/attachments/#{ctx.conversation.id}/#{suffix}")

      assert response(conn, 404) in [
               "File unavailable",
               "<p data-widget-download-error>File unavailable</p>"
             ]

      assert get_resp_header(conn, "content-disposition") == []
    end
  end

  test "existing admin BO chat testing path does not require a People identity", ctx do
    role =
      Zaq.Accounts.get_role_by_name("admin") ||
        Zaq.AccountsFixtures.role_fixture(%{name: "admin"})

    assert {:ok, _} = Zaq.Accounts.update_user(ctx.user, %{role_id: role.id})
    assert response(get(ctx.conn, ctx.path), 200) == "Exact download bytes"
  end

  test "the former dedicated BO route is absent", ctx do
    assert Phoenix.Router.route_info(
             ZaqWeb.Router,
             "GET",
             "/bo/delivered-files/#{ctx.conversation.id}/#{ctx.message.id}/0",
             "localhost"
           ) == :error
  end
end
