defmodule Zaq.Channels.DeliveredAttachmentsTest do
  use Zaq.DataCase, async: true

  alias Zaq.Accounts
  alias Zaq.Channels.{CommunicationBridge, DataSourceBridge, DeliveredAttachments}
  alias Zaq.Channels.Materializers.DataSourceDocument
  alias Zaq.Engine.{ChannelConfig, Conversations, HistoryIngress}
  alias Zaq.Engine.Conversations.Message
  alias Zaq.Engine.Conversations.Transcript
  alias Zaq.Engine.Messages.Incoming
  alias Zaq.People.IdentityResolver
  alias Zaq.Storage
  alias Zaq.Storage.{EntryCatalog, VolumeConfig}
  alias Zaq.TestSupport.DiskConfigFixture

  setup do
    Zaq.System.set_global_base_url("https://zaq.example.test")

    widget =
      %ChannelConfig{}
      |> ChannelConfig.changeset(%{
        name: "Download widget",
        provider: "web_widget",
        kind: "retrieval",
        enabled: true
      })
      |> Repo.insert!()

    scope = %{provider: "web_widget", channel_config_id: widget.id, sender_id: "verified-reader"}
    {:ok, person} = IdentityResolver.resolve_channel_sender(scope)
    actor = %{person: %{id: person.id}}
    disk = DiskConfigFixture.get_or_create!()
    {:ok, opts} = VolumeConfig.opts_for_channel_config(disk)
    volume = opts |> Keyword.fetch!(:storage_config) |> Keyword.fetch!(:default_volume)
    namespace = "delivered-files-#{Ecto.UUID.generate()}"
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
        %{actor: actor}
      )

    {:ok, source} = DataSourceDocument.source_metadata(record)

    descriptor =
      Zaq.Contracts.Record.attachment_metadata(%{
        record
        | attributes: Map.put(record.attributes, "materialization_source", source)
      })

    incoming =
      Incoming.new(%{
        provider: :web_widget,
        author_id: scope.sender_id,
        channel_id: Ecto.UUID.generate(),
        message_id: Ecto.UUID.generate(),
        content: "Question",
        routing_context: %{channel_config_id: widget.id, conversation_type: :one_to_one}
      })
      |> CommunicationBridge.put_conversation_identity()

    {:ok, prepared} = Conversations.prepare_channel_input(person, incoming, nil)
    {:ok, binding} = Conversations.admit_incoming(prepared)
    {:ok, _} = HistoryIngress.capture_resolved(prepared, person.id, :direct)
    # Retrieval accepts already persisted sources; PR5 source preservation is tracked separately.
    transcript =
      Repo.get_by!(Transcript,
        provider: widget.provider,
        channel_config_id: widget.id,
        external_channel_id: prepared.channel_id,
        strategy: "direct"
      )

    {:ok, stored} =
      Conversations.append_canonical_message(
        transcript.id,
        %{role: "assistant", content: "Historical delivered file", attachments: [descriptor]},
        %{
          provider: widget.provider,
          channel_config_id: widget.id,
          provenance: "historical_fixture"
        }
      )

    request = %{
      consumer: :widget,
      scope: scope,
      conversation_id: binding.conversation_id,
      message_id: stored.message_id,
      attachment_index: 0
    }

    {:ok,
     request: request,
     folder: folder,
     person: person,
     root: root,
     widget: widget,
     descriptor: descriptor,
     disk: disk}
  end

  test "reads a canonical delivered file only after message and current source authorization",
       context do
    event =
      Zaq.Event.new(context.request, :engine,
        opts: [action: :read_delivered_attachment, confidential: true]
      )

    assert %{response: {:ok, %{descriptor: descriptor, source_context: trusted}}} =
             Zaq.NodeRouter.dispatch(event)

    assert trusted.actor.person.id == context.person.id
    assert trusted.skip_permissions == false
    assert {:ok, locator} = DataSourceDocument.source_locator(descriptor)

    assert {:ok, %{record: current}} =
             DataSourceBridge.get_file(
               locator["provider"],
               %{"config_id" => to_string(locator["config_id"]), "file_id" => locator["file_id"]},
               trusted
             )

    assert {:ok, _} =
             Zaq.Materialization.materialize(
               current.materialization_handle,
               trusted,
               "Unavailable"
             )

    assert {:ok,
            %{content: "Exact source bytes ü", filename: "proof.txt", content_type: "text/plain"}} =
             DeliveredAttachments.read(context.request)

    assert {:ok, _} =
             Storage.replace_document_grants(context.folder.id, [], skip_permissions: true)

    assert {:error, _} = DeliveredAttachments.read(context.request)
    assert File.read!(Path.join(context.root, "proof.txt")) == "Exact source bytes ü"
  end

  test "wrong sender, connector, message, index and absent identity fail closed", context do
    for request <- [
          put_in(context.request, [:scope, :sender_id], "someone-else"),
          put_in(context.request, [:scope, :channel_config_id], context.widget.id + 100_000),
          %{context.request | message_id: Ecto.UUID.generate()},
          %{context.request | conversation_id: Ecto.UUID.generate()},
          %{context.request | attachment_index: -1},
          %{context.request | attachment_index: 1},
          Map.delete(context.request, :scope)
        ] do
      assert {:error, _} = DeliveredAttachments.read(request)
    end
  end

  test "a deleted file does not redeem a stale browser reference", context do
    File.rm!(Path.join(context.root, "proof.txt"))
    assert {:error, _} = DeliveredAttachments.read(context.request)
  end

  test "disabled sources cannot be downloaded", context do
    context.disk |> ChannelConfig.changeset(%{enabled: false}) |> Repo.update!()
    assert {:error, _} = DeliveredAttachments.read(context.request)
  end

  test "both role APIs require confidential events", context do
    for destination <- [:engine, :channels] do
      event =
        Zaq.Event.new(context.request, destination, opts: [action: :read_delivered_attachment])

      assert %{response: {:error, :confidential_event_required}} = Zaq.NodeRouter.dispatch(event)
    end
  end

  test "widget ingress uses the fixed download command and verified adapter scope", context do
    alias Zaq.Channels.Web.{Command, Context}
    alias Zaq.Channels.WebBridge

    {:ok, command} =
      Command.new(%{
        request_id: "download",
        type: :attachment_download,
        conversation_id: context.request.conversation_id,
        params: %{message_id: context.request.message_id, attachment_index: 0}
      })

    {:ok, trusted} =
      Context.new(nil,
        consumer: :widget,
        sender_id: context.request.scope.sender_id,
        channel_config_id: context.widget.id
      )

    assert {:ok, %{content: "Exact source bytes ü"}} =
             WebBridge.from_adapter(context.widget, command, context: trusted)

    assert {:error, _} =
             WebBridge.from_adapter(%{id: context.widget.id + 1}, command, context: trusted)

    {:ok, foreign} =
      Context.new(nil,
        consumer: :widget,
        sender_id: "someone-else",
        channel_config_id: context.widget.id
      )

    assert {:error, _} = WebBridge.from_adapter(context.widget, command, context: foreign)
  end

  test "BO reads preserve current chat testing admission and exact conversation authorization",
       context do
    user = Zaq.AccountsFixtures.super_admin_fixture(%{must_change_password: false})

    {:ok, conversation} =
      Conversations.create_conversation(%{
        user_id: user.id,
        channel_type: "bo",
        title: "Stored files"
      })

    {:ok, message} =
      Conversations.add_message(conversation, %{role: "assistant", content: "Historical file"})

    message |> Message.canonical_changeset(%{attachments: [context.descriptor]}) |> Repo.update!()

    request = %{
      consumer: :bo,
      conversation_id: conversation.id,
      message_id: message.id,
      attachment_index: 0
    }

    assert {:ok, %{content: "Exact source bytes ü"}} =
             DeliveredAttachments.read(request, %{actor: %{user_id: user.id}})

    other = Zaq.AccountsFixtures.user_fixture()

    assert {:error, _} =
             DeliveredAttachments.read(request, %{
               actor: %{user_id: other.id},
               skip_permissions: true
             })

    assert {:error, _} = DeliveredAttachments.read(request)
    role = Zaq.AccountsFixtures.role_fixture()
    {:ok, _} = Accounts.update_user(user, %{role_id: role.id})

    assert {:ok, %{content: "Exact source bytes ü"}} =
             DeliveredAttachments.read(request, %{actor: %{user_id: user.id, role: "super_admin"}})

    {:ok, _} = Accounts.delete_user(user)

    assert {:error, _} =
             DeliveredAttachments.read(request, %{
               actor: %{user_id: user.id},
               skip_permissions: true
             })
  end

  test "request-owned widget streaming reuses exact message and source authorization", context do
    alias Zaq.Channels.Web.{Command, Context}
    alias Zaq.Channels.WebBridge
    reference = make_ref()

    {:ok, command} =
      Command.new(%{
        request_id: "stream-download",
        type: :attachment_download,
        conversation_id: context.request.conversation_id,
        params: %{message_id: context.request.message_id, attachment_index: 0}
      })

    {:ok, trusted} =
      Context.new(nil,
        consumer: :widget,
        sender_id: context.request.scope.sender_id,
        channel_config_id: context.widget.id,
        attachment_sink: %{owner: self(), reference: reference}
      )

    assert {:ok, %{attachment_stream: %{dispatcher: dispatcher}}} =
             WebBridge.from_adapter(context.widget, command, context: trusted)

    monitor = Process.monitor(dispatcher)
    assert_receive {:web_attachment_stream, ^reference, "response.attachment.started", _}
    assert_receive {:web_attachment_stream, ^reference, "response.attachment.started", _}

    assert_receive {:web_attachment_stream, ^reference, "response.attachment.metadata",
                    %{source: source, value: metadata}},
                   1_000

    assert metadata.filename == "proof.txt"
    send(source, {:web_attachment_ack, reference, self()})

    assert_receive {:web_attachment_stream, ^reference, "response.attachment.chunk",
                    %{source: ^source, value: "Exact source bytes ü"}}

    send(source, {:web_attachment_ack, reference, self()})
    assert_receive {:web_attachment_stream, ^reference, "response.attachment.complete", nil}
    assert_receive {:DOWN, ^monitor, :process, ^dispatcher, :normal}
  end
end
