defmodule ZaqWeb.Components.DeliveredAttachmentTest do
  use ZaqWeb.ConnCase, async: true
  import Phoenix.LiveViewTest
  alias ZaqWeb.Components.ChatMessage
  alias ZaqWeb.Components.DesignSystem.IngestionFileIcon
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

  test "chat reuses ingestion file icons for MIME-only native documents and ordinary files" do
    cases = [
      {"Google document", "application/vnd.google-apps.document", "DOCS"},
      {"Google sheet", "application/vnd.google-apps.spreadsheet", "SHEETS"},
      {"report.pdf", "application/pdf", "PDF"},
      {"report.docx", nil, "DOCX"}
    ]

    for {name, mime, label} <- cases do
      icon =
        render_component(&IngestionFileIcon.file_icon/1,
          name: name,
          mime_type: mime
        )

      assert icon =~ label

      html =
        render_component(&ChatMessage.assistant_bubble/1,
          content: "File",
          timestamp: nil,
          attachments: [%{"name" => name, "mime_type" => mime}]
        )

      assert html =~ label
      assert html =~ "zaq-chat-attachment__file-icon"
      refute html =~ "googleusercontent.com"
    end
  end

  test "ingestion provider icon preference and generic fallback stay in the shared icon component" do
    html =
      render_component(&IngestionFileIcon.file_icon/1,
        name: "Native document",
        icon_url: "https://provider.example/icon.png"
      )

    assert html =~ ~s(src="https://provider.example/icon.png")

    for name <- ["unknown.zzz", "Extensionless", String.duplicate("long", 150)] do
      html =
        render_component(&ChatMessage.assistant_bubble/1,
          content: "File",
          timestamp: nil,
          attachments: [%{"name" => name}]
        )

      assert html =~ "currentColor"
      assert html =~ "polyline"
    end
  end

  test "attachment counts preserve card order and use the existing drawer for four or more files" do
    for count <- [1, 2, 3, 4, 5, 6, 7, 9, 10, 12, 13, 15, 24] do
      attachments =
        for index <- 1..count,
            do: %{
              "name" => "#{index}-#{String.duplicate("long", 20)}.pdf",
              "mime_type" => "application/pdf",
              "message_id" => "answer-#{count}",
              "attachment_index" => index - 1,
              "preview_message_id" => "answer-#{count}",
              "preview_attachment_index" => index - 1,
              "download_url" => "/bo/chat/attachments/conversation/answer-#{count}/#{index - 1}"
            }

      html =
        render_component(&ChatMessage.assistant_bubble/1,
          content: "Files",
          timestamp: nil,
          attachments: attachments,
          attachment_preview_event: "preview_attachment"
        )

      document = LazyHTML.from_fragment(html)
      cards = LazyHTML.query(document, "[data-testid=chat-attachment]")

      assert Enum.count(LazyHTML.query(document, ".zaq-ingestion-file-grid-card")) ==
               Enum.count(cards)

      assert Enum.count(LazyHTML.query(document, ".zaq-file-summary--inline")) ==
               Enum.count(cards)

      assert Enum.count(cards) == if(count <= 3, do: count, else: count + 3)

      assert LazyHTML.attribute(LazyHTML.query(document, "a[download]"), "href") ==
               Enum.map(
                 if(count <= 3, do: attachments, else: Enum.take(attachments, 3) ++ attachments),
                 & &1["download_url"]
               )

      inline =
        LazyHTML.query(document, ".zaq-chat-attachments:not(.zaq-chat-attachments--drawer)")

      assert Enum.count(LazyHTML.query(inline, "[data-testid=chat-attachment]")) == min(count, 3)
      drawer = LazyHTML.query(document, ".zaq-drawer-overlay")

      if count <= 3 do
        assert Enum.empty?(drawer)
        assert Enum.empty?(LazyHTML.query(document, "[aria-haspopup=dialog]"))
      else
        assert Enum.count(drawer) == 1
        assert LazyHTML.attribute(drawer, "hidden") == [""]
        assert LazyHTML.attribute(drawer, "phx-hook") == ["DialogOverlay"]
        trigger = LazyHTML.query(document, "button[aria-haspopup=dialog]")
        assert String.trim(LazyHTML.text(trigger)) == "+#{count - 3}"
        assert LazyHTML.attribute(trigger, "aria-expanded") == ["false"]
        assert LazyHTML.attribute(trigger, "phx-click") |> hd() =~ "zaq:dialog-open"
        assert Enum.count(LazyHTML.query(drawer, "[data-testid=chat-attachment]")) == count

        assert LazyHTML.attribute(
                 LazyHTML.query(drawer, "button[aria-label='Close drawer']"),
                 "phx-click"
               )
               |> hd() =~ "zaq:dialog-close"
      end
    end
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

  test "repeated file sets retain distinct drawer and focus-return identities per message" do
    attachments = for index <- 1..5, do: %{"name" => "file-#{index}.pdf"}

    ids =
      for group_id <- ["first-message", "second-message"] do
        html =
          render_component(&ChatMessage.assistant_bubble/1,
            content: "Files",
            timestamp: nil,
            attachments: attachments,
            attachment_group_id: group_id
          )

        document = LazyHTML.from_fragment(html)
        [id] = LazyHTML.attribute(LazyHTML.query(document, ".zaq-drawer-overlay"), "id")

        assert LazyHTML.attribute(
                 LazyHTML.query(document, "button[aria-haspopup=dialog]"),
                 "aria-controls"
               ) == [id]

        id
      end

    assert length(Enum.uniq(ids)) == 2
  end

  test "TXT and unknown file icons inherit the shared theme-aware fallback color" do
    for name <- ["notes.txt", "extensionless", "unknown.zzz"] do
      html =
        render_component(&ChatMessage.assistant_bubble/1,
          content: "File",
          timestamp: nil,
          attachments: [%{"name" => name, "mime_type" => "text/plain"}]
        )

      document = LazyHTML.from_fragment(html)
      icon = LazyHTML.query(document, "svg.zaq-file-icon--generic")
      assert Enum.count(icon) == 1
      assert LazyHTML.attribute(icon, "stroke") == ["currentColor"]
      refute html =~ "text-black/"
    end
  end
end
