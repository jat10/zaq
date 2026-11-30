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
    assert attachment["download_url"] == "/bo/delivered-files/conversation/message/0"
    refute Jason.encode!(attachment) =~ "private"

    html =
      render_component(&ChatMessage.assistant_bubble/1,
        content: "File",
        timestamp: nil,
        attachments: [attachment]
      )

    assert html =~ ~s(href="/bo/delivered-files/conversation/message/0")
    assert html =~ "proof.pdf"
    assert html =~ "Download"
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
end
