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

  property "only configured ZAQ origin and encoded message identity form download URLs" do
    check all(
            conversation <- string(:printable, min_length: 1, max_length: 80),
            message <- string(:printable, min_length: 1, max_length: 80)
          ) do
      descriptor = %{
        "downloadable" => true,
        "message_id" => message,
        "attachment_index" => 0,
        "download_url" => "https://forged.example/secret"
      }

      [public] =
        Attachments.with_download_urls([descriptor], "https://zaq.example/base", 12, conversation)

      uri = URI.parse(public["download_url"])
      assert uri.host == "zaq.example"
      assert uri.scheme == "https"
      assert uri.query == nil
      assert uri.fragment == nil

      assert uri.path ==
               "/base/channels/widget-files/12/#{URI.encode_www_form(conversation)}/#{URI.encode_www_form(message)}/0"
    end
  end

  test "missing or invalid host URL leaves metadata visible without a download target" do
    descriptor = %{
      "downloadable" => true,
      "message_id" => "message",
      "attachment_index" => 0,
      "download_url" => "https://forged.example/secret"
    }

    for base <- [
          nil,
          "",
          "/relative",
          "javascript:invalid",
          "https://user:secret@zaq.example",
          "https://zaq.example?token=secret"
        ] do
      assert [%{"downloadable" => false} = public] =
               Attachments.with_download_urls([descriptor], base, 12, "conversation")

      refute Map.has_key?(public, "download_url")
    end
  end
end
