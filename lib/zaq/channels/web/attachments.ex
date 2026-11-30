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

  @doc "Adds host-owned download URLs from configured public ZAQ origin and stored message identity."
  def with_download_urls(descriptors, base_url, widget_id, conversation_id) do
    Enum.map(descriptors, fn descriptor ->
      descriptor = Map.delete(descriptor, "download_url")

      with true <- descriptor["downloadable"] == true,
           %URI{scheme: scheme, host: host, userinfo: nil, query: nil, fragment: nil} <-
             URI.parse(base_url || ""),
           true <- scheme in ["https", "http"] and is_binary(host) and host != "",
           true <- is_integer(widget_id) and widget_id > 0 and is_binary(conversation_id) do
        path =
          Enum.map_join(
            [
              to_string(widget_id),
              conversation_id,
              descriptor["message_id"],
              to_string(descriptor["attachment_index"])
            ],
            "/",
            &URI.encode_www_form/1
          )

        Map.put(
          descriptor,
          "download_url",
          String.trim_trailing(base_url, "/") <> "/channels/widget-files/" <> path
        )
      else
        _ -> Map.put(descriptor, "downloadable", false)
      end
    end)
  end
end
