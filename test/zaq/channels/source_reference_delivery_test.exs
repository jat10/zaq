defmodule Zaq.Channels.SourceReferenceDeliveryTest do
  use ExUnit.Case, async: true
  use ExUnitProperties

  alias Zaq.Channels.Delivery.{Attachments, Plan}
  alias Zaq.Channels.{TransportRequirements, WebBridge}
  alias Zaq.Contracts.Record
  alias Zaq.Engine.Messages.Outgoing

  property "source references stay in one validated publication without uploads or content acquisition" do
    check all(count <- integer(1..128)) do
      outgoing = outgoing(count)
      {:ok, snapshot} = WebBridge.capability_snapshot(%{provider: :web})

      {:ok, requirements} =
        TransportRequirements.resolve(snapshot, %{provider: :web, kind: :retrieval, settings: %{}})

      assert requirements.transfer_mode == :source_references
      assert {:ok, plan} = Attachments.build_plan(outgoing, requirements)
      assert :ok = Plan.validate(plan, count)
      assert [%{attachment_refs: refs}] = plan.groups
      assert refs == Enum.to_list(0..(count - 1))
      assert [%{operation: :send, attachment_refs: ^refs}] = plan.steps
    end
  end

  test "a declared reference count limit rejects rather than splitting one answer into repeated identities" do
    {:ok, snapshot} = WebBridge.capability_snapshot(%{provider: :web_widget})

    {:ok, requirements} =
      TransportRequirements.resolve(snapshot, %{kind: :retrieval, settings: %{}})

    requirements = %{requirements | max_attachments_per_message: 1}

    assert {:error, {:attachment_limit_exceeded, 0, :message_too_large}} =
             Attachments.build_plan(outgoing(2), requirements)
  end

  defp outgoing(count) do
    %Outgoing{
      provider: :web,
      channel_id: "bo",
      body: "Files",
      attachments:
        for(
          index <- 1..count,
          do: %Record{
            id: "file-#{index}",
            kind: :file,
            name: "file-#{index}.txt",
            mime_type: "text/plain",
            size: nil
          }
        )
    }
  end
end
