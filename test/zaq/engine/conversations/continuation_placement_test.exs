defmodule Zaq.Engine.Conversations.ContinuationPlacementTest do
  use Zaq.DataCase, async: true
  use ExUnitProperties
  import Zaq.ChannelDeliveryFixtures, only: [with_mattermost_file_limit: 1]

  alias Zaq.Accounts.People
  alias Zaq.Channels.CommunicationBridge
  alias Zaq.Channels.Delivery.{Plan, Result}
  alias Zaq.Channels.Delivery.Plan.Step
  alias Zaq.Channels.{DeliveryConfirmation, TransportRequirements}
  alias Zaq.Contracts.Record
  alias Zaq.Engine.{ChannelConfig, Conversations, HistoryDeliveryWorker, HistoryIngress}
  alias Zaq.Engine.Conversations.{Message, Transcript, TranscriptHistory, TranscriptMessage}
  alias Zaq.Engine.History.Facts
  alias Zaq.Engine.Messages.{Incoming, Outgoing, SourceIdentity}
  alias Zaq.Permissions

  for kind <- [:direct, :channel] do
    @kind kind
    test "#{kind} 10+5 confirmation places only the continuation in its delivered child" do
      ctx = execution(@kind)
      response = {:ok, result()}
      assert ^response = DeliveryConfirmation.record_attempt(response, ctx.outgoing, [])

      primary = Repo.get!(Message, ctx.answer.id)
      continuation = Repo.get_by!(Message, external_message_id: "continuation")
      assert length(primary.attachments) == 10
      assert length(continuation.attachments) == 5
      assert [root] = placements(primary)
      assert root.id == ctx.root.id
      assert root.external_thread_id == nil
      assert [child] = placements(continuation)
      assert child.external_thread_id == "root-post"
      assert child.parent_id == root.id
      assert child.strategy == root.strategy
      assert child.permission_resource_id == root.permission_resource_id
      assert continuation.metadata["history_association"]["transcript_ids"] == [child.id]
      assert continuation.metadata["delivery_part"]["thread_id"] == "root-post"

      grant(ctx.root, ctx.person)
      assert {:ok, messages} = TranscriptHistory.list(ctx.person, child.id, [])
      assert Enum.map(messages, & &1.message_id) == [continuation.id]
      {:ok, outsider} = People.create_person(%{"full_name" => "Unrelated reader"})
      assert {:error, _} = TranscriptHistory.list(outsider, child.id, [])

      assert ^response = DeliveryConfirmation.record_attempt(response, ctx.outgoing, [])
      assert [^child] = placements(Repo.get!(Message, continuation.id))
      assert Repo.aggregate(from(t in Transcript, where: t.parent_id == ^root.id), :count) == 1

      assert Repo.aggregate(
               from(m in Message, where: m.external_message_id == "continuation"),
               :count
             ) == 1
    end

    test "#{kind} confirmation reuses an existing child and recovery is idempotent" do
      ctx = execution(@kind)
      existing = capture(ctx, "root-post", "existing-reply")
      assert {:ok, _} = DeliveryConfirmation.record_attempt({:ok, result()}, ctx.outgoing, [])
      continuation = Repo.get_by!(Message, external_message_id: "continuation")
      assert [%{id: child_id}] = placements(continuation)
      assert child_id == existing.transcript_id

      for id <- [continuation.id, ctx.answer.id, continuation.id] do
        assert :ok = HistoryDeliveryWorker.perform(%Oban.Job{args: %{"message_id" => id}})
      end

      assert length(placements(continuation)) == 1

      assert Repo.aggregate(from(t in Transcript, where: t.parent_id == ^ctx.root.id), :count) ==
               1

      assert Repo.aggregate(
               from(p in TranscriptMessage, where: p.message_id == ^continuation.id),
               :count
             ) == 1
    end

    test "#{kind} input already in a thread keeps primary and continuation in that child" do
      ctx = execution(@kind, thread_id: "existing-thread")

      assert {:ok, _} =
               DeliveryConfirmation.record_attempt(
                 {:ok, result("existing-thread", "existing-thread")},
                 ctx.outgoing,
                 []
               )

      assert [primary_child] = placements(Repo.get!(Message, ctx.answer.id))

      assert [continuation_child] =
               placements(Repo.get_by!(Message, external_message_id: "continuation"))

      assert primary_child.id == ctx.input_transcript.id
      assert continuation_child.id == primary_child.id
      assert primary_child.parent_id == ctx.root.id

      assert Repo.aggregate(
               from(t in Transcript, where: t.parent_id == ^primary_child.id),
               :count
             ) == 0

      assert Repo.aggregate(from(t in Transcript, where: t.parent_id == ^ctx.root.id), :count) ==
               1
    end
  end

  property "the same delivered thread ID remains isolated by connector and channel" do
    check all(thread <- string(:alphanumeric, min_length: 1, max_length: 24), max_runs: 5) do
      first = execution(:direct)
      other_connector = execution(:direct)
      other_channel = execution(:direct, config: first.config, channel_id: "other-channel")

      ids =
        for {ctx, index} <- Enum.with_index([first, other_connector, other_channel]) do
          post = "continuation-#{index}"
          primary = "primary-#{ctx.config.id}-#{index}"

          assert {:ok, _} =
                   DeliveryConfirmation.record_attempt(
                     {:ok, result(thread, nil, post, primary)},
                     ctx.outgoing,
                     []
                   )

          assert Repo.get!(Message, ctx.answer.id).external_message_id == primary

          message =
            Repo.get_by!(Message,
              external_message_id: post,
              source_account_key: SourceIdentity.account_key("mattermost", ctx.config.id, nil)
            )

          assert [child] = placements(message)
          assert child.channel_config_id == ctx.config.id
          assert child.external_channel_id == ctx.outgoing.channel_id
          assert child.external_thread_id == thread
          assert child.parent_id == ctx.root.id
          child.id
        end

      assert length(Enum.uniq(ids)) == 3
    end
  end

  test "invalid execution or delivery scopes cannot create a child or placement" do
    ctx = execution(:direct)
    other = execution(:direct)
    base = continuation_request(ctx)
    initial_count = Repo.aggregate(Transcript, :count)

    for invalid <- [
          %{base | user_message_id: other.input.id},
          %{base | assistant_message_id: other.answer.id},
          %{base | channel_config_id: other.config.id},
          %{base | channel_id: "other-channel"},
          %{base | provider: "discord"}
        ] do
      assert {:error, _} = HistoryIngress.record_confirmation(invalid)
      assert Repo.aggregate(Transcript, :count) == initial_count
      refute Repo.get_by(Message, external_message_id: "continuation")
    end
  end

  test "concurrent duplicate confirmations and recovery workers share one child and placement" do
    ctx = execution(:direct)
    request = continuation_request(ctx)
    tasks = for _ <- 1..3, do: Task.async(fn -> HistoryIngress.record_confirmation(request) end)
    assert [{:ok, id}, {:ok, id}, {:ok, id}] = Task.await_many(tasks)
    refute Repo.get_by(TranscriptMessage, message_id: id)

    tasks =
      for _ <- 1..3,
          do:
            Task.async(fn ->
              HistoryDeliveryWorker.perform(%Oban.Job{args: %{"message_id" => id}})
            end)

    assert [:ok, :ok, :ok] = Task.await_many(tasks)
    assert [child] = placements(Repo.get!(Message, id))
    assert child.external_thread_id == "root-post"
    assert child.parent_id == ctx.root.id
    assert Repo.aggregate(from(p in TranscriptMessage, where: p.message_id == ^id), :count) == 1
    assert Repo.aggregate(from(t in Transcript, where: t.parent_id == ^ctx.root.id), :count) == 1
  end

  test "unthreaded continuations keep the verified input transcript" do
    ctx = execution(:direct)
    request = %{continuation_request(ctx) | thread_id: nil}
    assert {:ok, id} = HistoryIngress.record_confirmation(request)
    assert :ok = HistoryDeliveryWorker.perform(%Oban.Job{args: %{"message_id" => id}})
    assert [%{id: root_id}] = placements(Repo.get!(Message, id))
    assert root_id == ctx.root.id
    assert Repo.aggregate(from(t in Transcript, where: t.parent_id == ^root_id), :count) == 0
  end

  test "a delivered thread different from the input thread is a sibling, never a nested child" do
    ctx = execution(:direct, thread_id: "original-thread")

    assert {:ok, _} =
             DeliveryConfirmation.record_attempt(
               {:ok, result("delivered-thread", "original-thread")},
               ctx.outgoing,
               []
             )

    assert [child] = placements(Repo.get_by!(Message, external_message_id: "continuation"))
    assert child.external_thread_id == "delivered-thread"
    assert child.parent_id == ctx.root.id
    refute child.parent_id == ctx.input_transcript.id
    assert Repo.aggregate(from(t in Transcript, where: t.parent_id == ^ctx.root.id), :count) == 2
  end

  test "malformed delivered thread coordinates roll back without creating a transcript" do
    ctx = execution(:direct)
    count = Repo.aggregate(Transcript, :count)

    for thread <- ["", " ", -1, [], String.duplicate("x", 256)] do
      assert {:error, _} =
               HistoryIngress.record_confirmation(%{
                 continuation_request(ctx)
                 | thread_id: thread
               })

      assert Repo.aggregate(Transcript, :count) == count
      refute Repo.get_by(Message, external_message_id: "continuation")
    end
  end

  defp execution(kind, opts \\ []) do
    {:ok, person} = People.create_person(%{"full_name" => "History participant"})
    config = Keyword.get_lazy(opts, :config, &connector/0)
    channel = Keyword.get(opts, :channel_id, "channel")
    thread = Keyword.get(opts, :thread_id)
    type = if kind == :direct, do: :one_to_one, else: :room
    ctx = %{kind: kind, person: person, config: config, channel: channel}
    captured = capture(ctx, thread, Ecto.UUID.generate())
    input_transcript = Repo.get!(Transcript, captured.transcript_id)

    root =
      if input_transcript.parent_id,
        do: Repo.get!(Transcript, input_transcript.parent_id),
        else: input_transcript

    input = Repo.get!(Message, captured.message_id)

    incoming =
      Incoming.new(%{
        content: "Question",
        provider: :mattermost,
        channel_id: channel,
        thread_id: thread,
        author_id: "sender",
        message_id: input.external_message_id,
        routing_context: %{channel_config_id: config.id, conversation_type: type}
      })
      |> CommunicationBridge.put_conversation_identity()

    {:ok, binding} = Conversations.admit_incoming(incoming)

    {:ok, %{assistant_message_id: answer_id}} =
      Conversations.finalize_incoming(
        binding.user_message_id,
        binding.finalization_token,
        %{answer: "Answer", error: false}
      )

    answer = Repo.get!(Message, answer_id)

    outgoing = %Outgoing{
      provider: :mattermost,
      channel_id: channel,
      thread_id: thread,
      body: answer.content,
      routing_context: %{channel_config_id: config.id, conversation_type: type},
      metadata: %{
        user_message_id: input.id,
        assistant_message_id: answer.id,
        persisted_assistant_message_id: answer.id
      },
      attachments:
        for(
          index <- 0..14,
          do: %Record{id: "source-#{index}", kind: :file, name: "file-#{index}.txt"}
        )
    }

    Map.merge(ctx, %{
      input: input,
      answer: answer,
      outgoing: outgoing,
      root: root,
      input_transcript: input_transcript
    })
  end

  defp capture(ctx, thread, external_id) do
    {:ok, facts} =
      Facts.for_capture(%{
        provider: ctx.config.provider,
        channel_config_id: ctx.config.id,
        channel_id: ctx.channel,
        kind: ctx.kind,
        actor_person_id: ctx.person.id,
        thread_id: thread
      })

    {:ok, captured} =
      Conversations.capture_canonical_message(
        facts,
        %{
          role: "external",
          content: "Question",
          author_id: "sender",
          external_message_id: external_id
        },
        %{
          provider: ctx.config.provider,
          channel_config_id: ctx.config.id,
          provenance: "channel_adapter"
        }
      )

    captured
  end

  defp connector do
    %ChannelConfig{}
    |> ChannelConfig.changeset(
      with_mattermost_file_limit(%{
        provider: "mattermost",
        kind: "retrieval",
        name: "Continuation #{Ecto.UUID.generate()}",
        url: "https://example.invalid",
        token: "fixture"
      })
    )
    |> Repo.insert!()
  end

  defp placements(message),
    do:
      Repo.all(
        from p in TranscriptMessage,
          join: t in Transcript,
          on: t.id == p.transcript_id,
          where: p.message_id == ^message.id,
          select: t
      )

  defp grant(transcript, person) do
    assert {:ok, _} =
             Permissions.grant(
               {transcript.permission_resource_type, transcript.permission_resource_id},
               %{person_id: person.id, access_rights: ["read"]}
             )
  end

  defp continuation_request(ctx),
    do: %{
      confirmation: :confirmed,
      provider: "mattermost",
      channel_config_id: ctx.config.id,
      channel_id: ctx.channel,
      kind: ctx.kind,
      user_message_id: ctx.input.id,
      assistant_message_id: ctx.answer.id,
      content: "Additional files (2/2).",
      message_id: "continuation",
      thread_id: "root-post",
      delivery_part: %{attempt_id: Ecto.UUID.generate(), group_id: 1, primary?: false}
    }

  defp result(
         thread \\ "root-post",
         primary_thread \\ nil,
         continuation_id \\ "continuation",
         primary_id \\ "root-post"
       ) do
    steps =
      for {group, refs} <- [{0, Enum.to_list(0..9)}, {1, Enum.to_list(10..14)}],
          do: %Step{id: {:send, group}, operation: :send, group_id: group, attachment_refs: refs}

    plan = %Plan{
      requirements: %TransportRequirements{
        transfer_mode: :send_with_attachments,
        max_attachments_per_message: 10
      },
      groups: [],
      steps: steps,
      placement: :threaded
    }

    outcomes =
      for step <- steps, into: %{} do
        continuation? = step.group_id == 1

        {step.id,
         %{
           outcome: :confirmed,
           delivered_attachment_refs: step.attachment_refs,
           receipt: %{
             confirmation: :confirmed,
             message_id: if(continuation?, do: continuation_id, else: primary_id),
             attachment_refs: Map.new(step.attachment_refs, &{&1, "provider-#{&1}"})
           },
           publication: %{
             body: if(continuation?, do: "Additional files (2/2).", else: "Answer"),
             thread_id: if(continuation?, do: thread, else: primary_thread),
             continuation?: continuation?
           }
         }}
      end

    Result.new(plan, outcomes, Ecto.UUID.generate())
  end
end
