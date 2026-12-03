defmodule ZaqWeb.Components.DeliveredAttachmentTest do
  use ZaqWeb.ConnCase, async: true
  import Phoenix.LiveViewTest
  alias ZaqWeb.Components.ChatMessage
  alias ZaqWeb.Live.BO.Communication.MessageHelpers

  test "canonical assistant attachments project safe cards and a message-bound download URL" do
    source = %{
      "version" => 1,
      "type" => "data_source_document",
      "locator" => %{"provider" => "disk", "config_id" => 1, "file_id" => "private-source"}
    }

    message = %{
      id: "message",
      conversation_id: "conversation",
      attachments: [
        %{
          "name" => "proof.pdf",
          "mime_type" => "application/pdf",
          "size" => 12,
          "attributes" => %{"materialization_source" => source},
          "materialization_handle" => "private-capability"
        }
      ]
    }

    [attachment] = MessageHelpers.downloadable_attachments(message)
    assert attachment["download_url"] == "/bo/chat/attachments/conversation/message/0"
    refute Jason.encode!(attachment) =~ "private"

    html =
      render_component(&ChatMessage.assistant_bubble/1,
        content: "File",
        timestamp: nil,
        attachments: [attachment]
      )

    assert html =~ ~s(href="/bo/chat/attachments/conversation/message/0")
    assert html =~ "proof.pdf"
    assert html =~ "Download"
    download = html |> LazyHTML.from_fragment() |> LazyHTML.query("a[download]")
    assert LazyHTML.attribute(download, "target") == ["_blank"]
    assert LazyHTML.attribute(download, "rel") == ["noopener"]
    refute html =~ "private"
  end

  test "metadata-only files remain visible without inventing a download target" do
    [attachment] =
      MessageHelpers.downloadable_attachments(%{
        metadata: %{"attachments" => [%{"name" => "legacy.txt"}]}
      })

    refute Map.has_key?(attachment, "download_url")

    html =
      render_component(&ChatMessage.assistant_bubble/1,
        content: "File",
        timestamp: nil,
        attachments: [attachment]
      )

    assert html =~ "File unavailable"
  end

  test "preview uses message identity and keeps the native download outside its button" do
    html =
      render_component(&ChatMessage.assistant_bubble/1,
        content: "Files",
        timestamp: nil,
        attachment_preview_event: "preview_attachment",
        attachments: [
          %{
            "name" => "proof.txt",
            "preview_message_id" => "message",
            "preview_attachment_index" => 0,
            "download_url" => "/bo/chat/attachments/conversation/message/0"
          }
        ]
      )

    document = LazyHTML.from_fragment(html)
    preview = LazyHTML.query(document, "button[phx-click='preview_attachment']")
    assert LazyHTML.attribute(preview, "phx-value-message_id") == ["message"]
    assert LazyHTML.attribute(preview, "phx-value-attachment_index") == ["0"]
    assert LazyHTML.attribute(preview, "aria-label") == ["Preview proof.txt"]
    assert LazyHTML.query(preview, "a") |> Enum.empty?()
    assert LazyHTML.attribute(LazyHTML.query(document, "a[download]"), "target") == ["_blank"]

    assert LazyHTML.attribute(LazyHTML.query(document, ".zaq-chat-attachments"), "tabindex") == [
             "0"
           ]
  end
end
