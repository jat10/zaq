defmodule Zaq.Engine.History.Delivery do
  @moduledoc """
  Interprets normalized delivery confirmations using Engine history policy.

  Bridges supply normalized receipt evidence. Transport success and history
  persistence are separate results: a failed association must never encourage a
  caller to resend an already accepted message.
  """

  alias Zaq.Accounts.{BOActor, People, Person}
  alias Zaq.Engine.Conversations
  alias Zaq.Engine.History.CommunicationPolicy
  alias Zaq.Engine.HistoryIngress
  alias Zaq.Engine.Messages.Outgoing
  alias Zaq.Identity.ExecutionActor

  @doc "Stores authorized web references before publication without recording a transport receipt."
  @spec prepare_references(Outgoing.t(), map(), keyword()) :: {:ok, map()} | {:error, term()}
  def prepare_references(%Outgoing{provider: provider} = outgoing, reference, opts)
      when provider in [:web, "web"] do
    with true <-
           reference[:message_id] == outgoing.metadata[:assistant_message_id] ||
             {:error, :invalid_delivery_scope},
         {:ok, user} <- BOActor.current_user(opts[:actor]),
         {:ok, _} <-
           Conversations.prepare_display_delivery(user, display_request(outgoing, reference)) do
      {:ok, %{references: :stored}}
    end
  end

  def prepare_references(%Outgoing{provider: provider} = outgoing, reference, opts)
      when provider in [:web_widget, "web_widget"] do
    scope = %{
      provider: "web_widget",
      channel_config_id: outgoing.routing_context.channel_config_id,
      sender_id: outgoing.author_id
    }

    with true <-
           reference[:message_id] == outgoing.metadata[:assistant_message_id] ||
             {:error, :invalid_delivery_scope},
         {:ok, %{person: %{id: person_id}}} <- ExecutionActor.validate(opts[:actor]),
         %Person{} = person <-
           People.get_active_literal_person(person_id),
         {:ok, %{conversation: conversation}} <-
           Conversations.restore_channel_conversation(
             person,
             scope,
             outgoing.metadata[:conversation_id],
             limit: 1
           ),
         true <- conversation.external_channel_id == outgoing.channel_id,
         {:ok, :direct} <- CommunicationPolicy.kind(outgoing),
         {:ok, _} <-
           HistoryIngress.prepare_source_references(
             delivery_request(reference, outgoing, :direct)
           ) do
      {:ok, %{references: :stored}}
    else
      {:error, _} = error -> error
      _ -> {:error, :invalid_delivery_scope}
    end
  end

  def prepare_references(_, _, _), do: {:error, :invalid_delivery_scope}

  defp display_request(outgoing, reference) do
    metadata = outgoing.metadata || %{}

    %{
      conversation_id: metadata[:conversation_id],
      assistant_message_id: metadata[:assistant_message_id],
      user_message_id: metadata[:user_message_id],
      delivery_part: reference[:delivery_part],
      attachments: reference[:attachments]
    }
  end

  @doc "Records a confirmed delivery when its original history scope is available."
  def capture(response, outgoing, opts \\ [])

  def capture(
        {:ok,
         %{
           confirmation: :confirmed,
           attachment_delivery: :source_references,
           attachments: [_ | _]
         } = receipt},
        %Outgoing{provider: provider} = outgoing,
        opts
      )
      when provider in [:web, "web"] do
    request = display_request(outgoing, receipt)

    result =
      with {:ok, user} <- BOActor.current_user(opts[:actor]),
           do: Conversations.confirm_display_delivery(user, request)

    status =
      case result do
        {:ok, _} -> %{history_capture: :stored}
        {:error, reason} -> unavailable(reason)
      end

    {:ok, Map.merge(receipt, status)}
  end

  # A reserved UUID is not a stored Message; confirmation needs the stored answer.
  def capture(
        {:ok, %{confirmation: :confirmed} = receipt},
        %Outgoing{metadata: %{persisted_assistant_message_id: nil}},
        _opts
      ),
      do: {:ok, receipt}

  def capture(
        {:ok, %{confirmation: :confirmed} = receipt},
        %Outgoing{routing_context: %{channel_config_id: id}} = outgoing,
        opts
      )
      when is_integer(id) and id > 0 do
    case CommunicationPolicy.kind(outgoing) do
      {:ok, kind} -> capture_kind(receipt, outgoing, kind, opts)
      {:error, _} -> {:ok, receipt}
    end
  end

  def capture(response, _outgoing, _opts), do: response

  defp capture_kind(receipt, outgoing, kind, _opts) do
    request = delivery_request(receipt, outgoing, kind)

    if kind == :replicated or
         (is_binary(request.user_message_id) and is_binary(request.assistant_message_id)) do
      {:ok, Map.merge(receipt, association_status(request))}
    else
      {:ok, receipt}
    end
  end

  defp delivery_request(receipt, outgoing, kind) do
    id = outgoing.routing_context.channel_config_id
    metadata = outgoing.metadata || %{}

    request = %{
      confirmation: receipt[:confirmation],
      provider: to_string(outgoing.provider),
      channel_config_id: id,
      kind: kind,
      channel_id: delivery_channel_id(kind, outgoing, receipt),
      conversation_id:
        Map.get(outgoing.routing_context, :conversation_id) || receipt[:conversation_id],
      user_message_id: metadata[:user_message_id],
      assistant_message_id: metadata[:assistant_message_id],
      audience: receipt[:audience],
      source_scope:
        Map.get(receipt, :source_scope, Map.get(outgoing.routing_context, :source_scope)),
      message_id: receipt[:message_id],
      content: outgoing.body
    }

    request =
      case receipt[:delivery_part] do
        part when is_map(part) ->
          Map.merge(request, %{
            delivery_part: part,
            thread_id: outgoing.thread_id,
            attachments: Map.get(receipt, :attachments, []),
            attachment_delivery: receipt[:attachment_delivery]
          })

        _ ->
          request
      end

    request
  end

  defp delivery_channel_id(:replicated, _outgoing, %{audience: %{recipients: [first | _]}}),
    do: first

  defp delivery_channel_id(_, outgoing, _receipt), do: outgoing.channel_id

  defp association_status(request) do
    case HistoryIngress.capture_confirmed(request) do
      {:ok, _} -> %{history_capture: :stored}
      {:error, reason} -> unavailable(reason)
    end
  rescue
    _ -> unavailable(:history_capture_failed)
  catch
    :exit, _ -> unavailable(:history_capture_unavailable)
  end

  defp unavailable(reason) do
    safe =
      if reason in [
           :invalid_delivery_scope,
           :invalid_recipient_evidence,
           :no_linked_recipient,
           :invalid_execution_response,
           :conflicting_delivery_confirmation,
           :source_scope_mismatch,
           :unavailable_history_input,
           :source_conflict
         ], do: reason, else: :history_capture_unavailable

    %{history_capture: :unavailable, history_capture_error: safe}
  end
end
