defmodule Zaq.Ingestion.ImageMarkdown do
  @moduledoc """
  Formats standalone image transcription as Markdown for ingestion.

  Ingestion supplies the trusted source Record and active prompt. The Agent
  role transcribes the image through its existing Action.
  """

  alias Zaq.Agent.{Events, PromptTemplate}
  alias Zaq.Contracts.Record
  alias Zaq.Ingestion.{ExternalSource, FTSBackend, RecordSource}
  alias Zaq.NodeRouter

  @doc "Transcribes a trusted source Record and preserves its display name in Markdown."
  @spec convert(Record.t(), String.t(), map()) :: {:ok, String.t()} | {:error, atom()}
  def convert(%Record{} = record, extension, %{image_transcription_actor: actor} = context) do
    with {:ok, prompt} <- active_image_prompt(),
         {:ok, description} <- transcribe_image(record, prompt, actor, context) do
      name = image_name(record, extension)
      {:ok, build_image_markdown(name, description)}
    end
  end

  defp active_image_prompt do
    with {:ok, prompt} <- PromptTemplate.get_active("image_to_text"),
         false <- String.trim(prompt) == "" do
      {:ok, prompt}
    else
      _ -> {:error, :image_to_text_prompt_not_configured}
    end
  end

  defp transcribe_image(record, prompt, actor, context) do
    event =
      Events.build_transcribe_image_event(record, prompt, actor,
        materialization_max_bytes: RecordSource.max_input_bytes(),
        skip_permissions: context[:skip_permissions] == true
      )

    case NodeRouter.dispatch(event).response do
      {:ok, %{text: text}} -> validate_description(text)
      {:error, reason} when is_atom(reason) -> {:error, reason}
      _ -> {:error, :image_transcription_unavailable}
    end
  end

  defp validate_description(text) do
    description = text |> FTSBackend.sanitize_utf8_text() |> String.trim()

    if description == "" or String.starts_with?(description, "ERROR:"),
      do: {:error, :image_transcription_response_invalid},
      else: {:ok, description}
  end

  defp image_name(%Record{name: name}, _extension) when is_binary(name) and name != "",
    do: name |> Path.basename() |> FTSBackend.sanitize_utf8_text()

  defp image_name(%Record{id: id}, extension), do: ExternalSource.fallback_basename(id, extension)

  defp build_image_markdown(image_name, description) do
    quoted_description =
      description
      |> String.split("\n")
      |> Enum.map_join("\n", fn
        "" -> ">"
        line -> "> #{line}"
      end)

    "> **[Image: #{image_name}]**\n#{quoted_description}\n"
  end
end
