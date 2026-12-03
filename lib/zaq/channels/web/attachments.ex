defmodule Zaq.Channels.Web.Attachments do
  @moduledoc "Projects stored attachment metadata into message-bound browser descriptors."

  alias Zaq.Channels.Materializers.DataSourceDocument
  alias Zaq.Contracts.Record

  @doc "Returns bounded display fields and attachment positions without provider locators or handles."
  def project(attachments, message_id) when is_list(attachments) do
    attachments
    |> Enum.take(128)
    |> Enum.with_index()
    |> Enum.flat_map(fn
      {%{} = descriptor, index} ->
        safe = Record.attachment_metadata(descriptor)

        [
          %{
            "name" => safe["name"] || "Attachment",
            "mime_type" => safe["mime_type"] || "application/octet-stream",
            "size" => safe["size"],
            "message_id" => message_id,
            "attachment_index" => index,
            "downloadable" =>
              is_binary(message_id) and message_id != "" and
                match?({:ok, _}, DataSourceDocument.source_locator(safe))
          }
        ]

      _ ->
        []
    end)
  end

  def project(_attachments, _message_id), do: []
end
