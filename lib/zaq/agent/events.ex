defmodule Zaq.Agent.Events do
  @moduledoc """
  Standardized Agent role event builders and dispatchers.
  """

  alias Zaq.Contracts.Record
  alias Zaq.Event
  alias Zaq.Events.Helper

  @doc "Builds private image inference with the caller's revalidated source authority."
  @spec build_transcribe_image_event(Record.t(), String.t(), map(), keyword()) :: Event.t()
  def build_transcribe_image_event(%Record{} = record, prompt, actor, opts \\ []) do
    event_opts =
      [action: :transcribe_image, confidential: true] ++
        Keyword.take(opts, [:skip_permissions, :materialization_max_bytes])

    Event.new(%{record: record, prompt: prompt}, :agent,
      actor: actor,
      opts: event_opts
    )
  end

  @spec build_invoke_event(map(), atom(), keyword()) :: Event.t()
  def build_invoke_event(request, action, opts \\ []) when is_map(request) and is_atom(action) do
    Helper.build_invoke_event(:agent, request, action, opts)
  end

  @spec build_and_dispatch_invoke_event(map(), atom(), keyword()) :: Event.t()
  def build_and_dispatch_invoke_event(request, action, opts \\ [])
      when is_map(request) and is_atom(action) do
    Helper.build_and_dispatch_invoke_event(:agent, request, action, opts)
  end
end
