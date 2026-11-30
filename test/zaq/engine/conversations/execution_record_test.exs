defmodule Zaq.Engine.Conversations.ExecutionRecordTest do
  use Zaq.DataCase, async: true
  import Zaq.ChannelDeliveryFixtures, only: [with_mattermost_file_limit: 1]
  use ExUnitProperties

  alias Zaq.Accounts.People
  alias Zaq.Engine.ChannelConfig
  alias Zaq.Engine.Conversations
  alias Zaq.Engine.Conversations.{ExecutionRecord, Message, Transcript}
  alias Zaq.Permissions
  alias Zaq.Permissions.ChannelHistoryResource

  test "loaded receipt identity cannot be rebound by ordinary execution changesets" do
    owner = person()
    other_owner = person()
    root_input = message("user", "Root")
    other_root_input = message("user", "Other root")
    child_input = message("user", "Child")

    root =
      %ExecutionRecord{}
      |> ExecutionRecord.changeset(execution_attrs(owner, root_input, %{}))
      |> Repo.insert!()

    other_root =
      %ExecutionRecord{}
      |> ExecutionRecord.changeset(execution_attrs(owner, other_root_input, %{}))
      |> Repo.insert!()

    child =
      %ExecutionRecord{}
      |> ExecutionRecord.changeset(
        execution_attrs(owner, child_input, %{root_execution_id: root.id, status: "queued"})
      )
      |> Repo.insert!()

    for attrs <- [
          %{person_id: other_owner.id},
          %{user_message_id: other_root_input.id},
          %{finalization_token_hash: capability("replacement")},
          %{root_execution_id: other_root.id},
          %{root_execution_id: nil, status: "pending"}
        ] do
      refute ExecutionRecord.changeset(child, attrs).valid?
    end

    assert Conversations.change_execution_owner(child, other_owner.id).valid?
    assert Repo.get!(ExecutionRecord, child.id) == child
    consumed = child |> ExecutionRecord.changeset(%{status: "consumed"}) |> Repo.update!()
    refute ExecutionRecord.changeset(consumed, %{status: "queued"}).valid?
    refute ExecutionRecord.changeset(consumed, %{status: "unconsumed"}).valid?
  end

  defp person do
    {:ok, person} = People.create_person(%{"full_name" => "Execution Owner"})
    person
  end

  property "receipt rejection is monotone, idempotent and excludes arbitrary runtime diagnostics" do
    check all(
            status <- member_of(~w(queued consumed unconsumed)),
            diagnostic <- string(:alphanumeric, min_length: 1, max_length: 40),
            max_runs: 12
          ) do
      owner = person()
      root_input = message("user", "Root")
      child_input = message("user", "Correction")

      root =
        %ExecutionRecord{}
        |> ExecutionRecord.changeset(execution_attrs(owner, root_input, %{}))
        |> Repo.insert!()

      child =
        %ExecutionRecord{}
        |> ExecutionRecord.changeset(
          execution_attrs(owner, child_input, %{root_execution_id: root.id, status: status})
        )
        |> Repo.insert!()

      actor = %{person: %{id: owner.id}}
      expected = if status == "consumed", do: {:error, :input_consumed}, else: :ok

      assert Conversations.reject_execution_input(root_input.id, child_input.id, actor, %{
               private: diagnostic
             }) == expected

      after_rejection = Repo.get!(ExecutionRecord, child.id)

      assert after_rejection.status ==
               if(status == "consumed", do: "consumed", else: "unconsumed")

      assert after_rejection.public_answer_message_id == nil
      assert after_rejection.trace_entries == child.trace_entries
      assert after_rejection.usage == child.usage
      if status == "queued", do: assert(after_rejection.outcome["reason"] == "runtime_rejected")

      assert Conversations.reject_execution_input(
               root_input.id,
               child_input.id,
               actor,
               diagnostic
             ) == expected

      assert Repo.get!(ExecutionRecord, child.id) == after_rejection
      assert Repo.get!(ExecutionRecord, root.id) == root
    end
  end

  defp message(role, content) do
    %Message{}
    |> Message.canonical_changeset(%{role: role, content: content})
    |> Repo.insert!()
  end

  defp capability(seed) do
    seed |> then(&:crypto.hash(:sha256, &1)) |> Base.encode64()
  end

  defp execution_attrs(owner, input, overrides) do
    Map.merge(
      %{
        person_id: owner.id,
        user_message_id: input.id,
        status: "pending",
        finalization_token_hash: capability(Ecto.UUID.generate()),
        trace_entries: [%{"step" => "retrieval", "private" => "internal context"}],
        tool_results: [%{"tool" => "search", "private" => "internal result"}],
        usage: %{"prompt_tokens" => 31},
        outcome: %{"request_id" => "request-1"}
      },
      overrides
    )
  end

  test "child input receipts never own a second public answer" do
    owner = person()
    root_input = message("user", "Root")
    child_input = message("user", "Steering")
    answer = message("assistant", "Answer")

    root =
      %ExecutionRecord{}
      |> ExecutionRecord.changeset(execution_attrs(owner, root_input, %{}))
      |> Repo.insert!()

    for status <- ["queued", "consumed", "unconsumed"] do
      attrs = execution_attrs(owner, child_input, %{root_execution_id: root.id, status: status})

      assert {:ok, child} =
               %ExecutionRecord{} |> ExecutionRecord.changeset(attrs) |> Repo.insert()

      assert child.root_execution_id == root.id
      assert child.public_answer_message_id == nil
      refute ExecutionRecord.changeset(child, %{public_answer_message_id: answer.id}).valid?
    end

    refute ExecutionRecord.changeset(root, %{status: "consumed"}).valid?
    refute ExecutionRecord.changeset(root, %{root_execution_id: root.id, status: "queued"}).valid?

    refute ExecutionRecord.changeset(root, %{
             root_execution_id: Ecto.UUID.generate(),
             status: "completed",
             public_answer_message_id: answer.id
           }).valid?
  end

  test "a Person-bound private execution references canonical content without copying its trace" do
    owner = person()
    input = message("user", "Where is the document?")
    answer = message("assistant", "It is in the knowledge base.")

    execution =
      %ExecutionRecord{}
      |> ExecutionRecord.changeset(
        execution_attrs(owner, input, %{
          status: "completed",
          public_answer_message_id: answer.id
        })
      )
      |> Repo.insert!()

    assert execution.person_id == owner.id
    assert execution.user_message_id == input.id
    assert execution.public_answer_message_id == answer.id
    assert execution.trace_entries == [%{"step" => "retrieval", "private" => "internal context"}]
    assert execution.usage == %{"prompt_tokens" => 31}
    assert Repo.get!(Message, answer.id).trace == []
    assert Repo.get!(Message, answer.id).metadata == %{}
    assert Repo.get!(Message, input.id).trace == []
  end

  test "an authorized transcript read never includes a linked execution capability or trace" do
    owner = person()

    config =
      %ChannelConfig{}
      |> ChannelConfig.changeset(
        with_mattermost_file_limit(%{
          name: "Execution channel",
          provider: "mattermost",
          kind: "retrieval",
          url: "https://example.invalid",
          token: "fixture-token"
        })
      )
      |> Repo.insert!()

    {type, resource_id} = ChannelHistoryResource.for("mattermost", config.id, "room-1")

    transcript =
      %Transcript{}
      |> Transcript.changeset(%{
        strategy: "shared",
        provider: "mattermost",
        channel_config_id: config.id,
        scope_key: "room-1",
        external_channel_id: "room-1",
        permission_resource_type: type,
        permission_resource_id: resource_id
      })
      |> Repo.insert!()

    context = %{
      provider: "mattermost",
      channel_config_id: config.id,
      provenance: "provider_event"
    }

    assert {:ok, %{message_id: input_id}} =
             Conversations.append_canonical_message(
               transcript.id,
               %{role: "user", content: "Question", external_message_id: "user-post-1"},
               context
             )

    assert {:ok, %{message_id: answer_id}} =
             Conversations.append_canonical_message(
               transcript.id,
               %{role: "assistant", content: "Answer", external_message_id: "bot-post-1"},
               context
             )

    execution =
      %ExecutionRecord{}
      |> ExecutionRecord.changeset(
        execution_attrs(owner, Repo.get!(Message, input_id), %{
          status: "completed",
          public_answer_message_id: answer_id
        })
      )
      |> Repo.insert!()

    assert {:ok, _} =
             Permissions.grant({type, resource_id}, %{
               person_id: owner.id,
               access_rights: ["read"]
             })

    assert {:ok, history} = Conversations.list_canonical_messages(owner, transcript.id)
    assert Enum.map(history, & &1.message_id) == [input_id, answer_id]
    assert Enum.map(history, & &1.content) == ["Question", "Answer"]
    assert execution.trace_entries != []

    for item <- history do
      refute Map.has_key?(item, :trace_entries)
      refute Map.has_key?(item, :tool_results)
      refute Map.has_key?(item, :usage)
      refute Map.has_key?(item, :finalization_token_hash)
    end
  end

  test "a public answer cannot belong to two executions, even for different people" do
    first_owner = person()
    second_owner = person()
    input = message("user", "Question")
    answer = message("assistant", "Answer")

    first =
      execution_attrs(first_owner, input, %{
        status: "completed",
        public_answer_message_id: answer.id
      })

    assert {:ok, _} = %ExecutionRecord{} |> ExecutionRecord.changeset(first) |> Repo.insert()

    second =
      execution_attrs(second_owner, input, %{
        status: "completed",
        public_answer_message_id: answer.id
      })

    assert {:error, duplicate} =
             %ExecutionRecord{} |> ExecutionRecord.changeset(second) |> Repo.insert()

    assert %{public_answer_message_id: _} = errors_on(duplicate)
  end

  test "incomplete ownership or a raw capability is rejected before persistence" do
    input = message("user", "Question")
    owner = person()

    assert %{person_id: _} =
             %ExecutionRecord{}
             |> ExecutionRecord.changeset(execution_attrs(owner, input, %{person_id: nil}))
             |> errors_on()

    assert %{finalization_token_hash: _} =
             %ExecutionRecord{}
             |> ExecutionRecord.changeset(
               execution_attrs(owner, input, %{finalization_token_hash: "raw-secret-token"})
             )
             |> errors_on()

    assert {:error, missing_person} =
             %ExecutionRecord{}
             |> ExecutionRecord.changeset(
               execution_attrs(owner, input, %{person_id: 999_999_999})
             )
             |> Repo.insert()

    assert %{person_id: _} = errors_on(missing_person)

    assert_raise Ecto.ConstraintError, fn ->
      Repo.transaction(fn ->
        Repo.insert!(%ExecutionRecord{
          person_id: owner.id,
          user_message_id: input.id,
          status: "pending",
          finalization_token_hash: "raw-secret-token"
        })
      end)
    end
  end

  test "a capability hash cannot authorize two execution records" do
    owner = person()
    input = message("user", "Question")
    hash = capability("same-token")
    attrs = execution_attrs(owner, input, %{finalization_token_hash: hash})
    assert {:ok, _} = %ExecutionRecord{} |> ExecutionRecord.changeset(attrs) |> Repo.insert()

    assert {:error, duplicate} =
             %ExecutionRecord{} |> ExecutionRecord.changeset(attrs) |> Repo.insert()

    assert %{finalization_token_hash: _} = errors_on(duplicate)
  end

  test "pending and failed executions cannot claim an answer; completed executions require one" do
    owner = person()
    input = message("user", "Question")
    answer = message("assistant", "Answer")

    for status <- ["pending", "failed"] do
      assert %{public_answer_message_id: _} =
               %ExecutionRecord{}
               |> ExecutionRecord.changeset(
                 execution_attrs(owner, input, %{
                   status: status,
                   public_answer_message_id: answer.id
                 })
               )
               |> errors_on()
    end

    assert %{public_answer_message_id: _} =
             %ExecutionRecord{}
             |> ExecutionRecord.changeset(execution_attrs(owner, input, %{status: "completed"}))
             |> errors_on()

    assert %{status: _} =
             %ExecutionRecord{}
             |> ExecutionRecord.changeset(execution_attrs(owner, input, %{status: "unknown"}))
             |> errors_on()

    assert %{public_answer_message_id: _} =
             %ExecutionRecord{}
             |> ExecutionRecord.changeset(
               execution_attrs(owner, input, %{
                 status: "completed",
                 public_answer_message_id: input.id
               })
             )
             |> errors_on()
  end

  property "different request capabilities never become one execution identity" do
    owner = person()

    check all(
            seed <- StreamData.string(:alphanumeric, min_length: 1, max_length: 20),
            max_runs: 15
          ) do
      input = message("user", "Question #{System.unique_integer([:positive])}")
      hash = capability("#{System.unique_integer([:positive])}:#{seed}")

      assert {:ok, run} =
               %ExecutionRecord{}
               |> ExecutionRecord.changeset(
                 execution_attrs(owner, input, %{finalization_token_hash: hash})
               )
               |> Repo.insert()

      assert run.finalization_token_hash == hash
      assert run.public_answer_message_id == nil

      # A different token cannot introduce a competing answer owner for this input.
      assert {:error, duplicate} =
               %ExecutionRecord{}
               |> ExecutionRecord.changeset(
                 execution_attrs(owner, input, %{
                   finalization_token_hash: capability("competing:#{hash}")
                 })
               )
               |> Repo.insert()

      assert %{user_message_id: _} = errors_on(duplicate)
      assert Repo.get!(ExecutionRecord, run.id) == run
    end
  end
end
