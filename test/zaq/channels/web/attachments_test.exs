defmodule Zaq.Channels.Web.AttachmentsTest do
  use ExUnit.Case, async: true
  use ExUnitProperties
  alias Zaq.Channels.Web.Attachments

  property "descriptors never expose stored source locators or capabilities" do
    check all(
            name <- string(:alphanumeric, min_length: 1),
            secret <- string(:alphanumeric, min_length: 16)
          ) do
      stored = %{
        "name" => name,
        "mime_type" => "text/plain",
        "size" => 1,
        "materialization_handle" => secret,
        "attributes" => %{
          "materialization_source" => %{
            "version" => 1,
            "type" => "data_source_document",
            "locator" => %{"provider" => "disk", "config_id" => 1, "file_id" => secret}
          }
        }
      }

      assert [display] = Attachments.project([stored], "message")
      assert display["downloadable"]

      assert Map.keys(display) |> Enum.sort() ==
               ~w(attachment_index downloadable message_id mime_type name size)

      assert display["name"] == name
    end
  end

  test "original stored indices survive malformed descriptors and legacy sources stay unavailable" do
    assert [%{"attachment_index" => 1, "downloadable" => false}] =
             Attachments.project(["invalid", %{"name" => "legacy"}], "message")

    assert Attachments.project(nil, nil) == []
  end

  property "message-bound projection ignores forged host URLs" do
    check all(
            message <- string(:printable, min_length: 1, max_length: 80),
            target <- string(:printable, max_length: 150)
          ) do
      stored = %{
        "name" => "File",
        "download_url" => target,
        "url" => target,
        "attributes" => %{
          "materialization_source" => %{
            "version" => 1,
            "type" => "data_source_document",
            "locator" => %{"provider" => "disk", "config_id" => 1, "file_id" => "source"}
          }
        }
      }

      assert [display] = Attachments.project([stored], message)
      assert display["message_id"] == message
      assert display["attachment_index"] == 0
      assert display["downloadable"]
      refute Map.has_key?(display, "download_url")
      refute Map.has_key?(display, "url")
    end
  end
end
