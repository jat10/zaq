defmodule Zaq.Ingestion.Events do
  @moduledoc """
  Ingestion event builders and source access context.
  """

  use Boundary, top_level?: true, deps: [Zaq], check: [aliases: true]

  alias Zaq.Event
  alias Zaq.Events.TrustedContext
  alias Zaq.Identity.ExecutionActor

  @watch_actor %{kind: :system, subject: "ingestion:watch"}

  @doc "Execution identity for a watch revalidated by the ingestion worker."
  def watch_actor, do: @watch_actor

  @doc "Recovers source authority from the event actor and explicit permission option."
  @spec source_authority(Event.t()) :: {:ok, TrustedContext.t()} | {:error, :unauthorized}
  def source_authority(%Event{actor: actor, opts: opts}) do
    bypass = opts[:skip_permissions] == true

    case ExecutionActor.validate(actor) do
      {:ok, @watch_actor = watch} when bypass ->
        {:ok, %TrustedContext{actor: watch, skip_permissions: true}}

      {:ok, actor} when is_map_key(actor, :person) or actor.kind == :bo_user ->
        {:ok,
         %TrustedContext{actor: actor, skip_permissions: bypass and is_integer(actor[:user_id])}}

      _ ->
        {:error, :unauthorized}
    end
  end

  @doc "Builds a conversion event without broadcasting materialized content."
  @spec build_convert_document_event(map(), keyword()) :: Event.t()
  def build_convert_document_event(request, opts \\ []) when is_map(request) do
    Event.new(request, :ingestion,
      actor: opts[:actor],
      opts: [
        action: :convert_document_to_markdown,
        confidential: true,
        trace: opts[:trace] || %{}
      ]
    )
  end

  @doc "Builds a confidential request to index selected Channels Records."
  @spec build_enqueue_index_document_event(map(), keyword()) :: Event.t()
  def build_enqueue_index_document_event(request, opts \\ []) when is_map(request) do
    Event.new(request, :ingestion,
      actor: opts[:actor],
      opts: [
        action: :enqueue_index_document,
        confidential: true,
        back_office: opts[:back_office] == true
      ]
    )
  end

  @doc "Builds a confidential Ingestion event to set the direct watch state of signed Records."
  def build_set_document_watch_event(request, opts \\ []) when is_map(request) do
    Event.new(request, :ingestion,
      actor: opts[:actor],
      opts: [action: :set_document_watch, confidential: true]
    )
  end

  @doc "Builds an event for a processing operation whose payload must stay confidential."
  def build_processing_event(action, request, opts \\ [])
      when action in [:chunk_content, :generate_embeddings, :store_embedded_chunks] and
             is_map(request) do
    Event.new(request, :ingestion,
      actor: opts[:actor],
      opts: [action: action, confidential: true]
    )
  end
end
