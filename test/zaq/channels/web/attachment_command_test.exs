defmodule Zaq.Channels.Web.AttachmentCommandTest do
  use ExUnit.Case, async: true
  use ExUnitProperties
  alias Zaq.Channels.Web.Command

  test "download parameters contain only a delivered message and bounded index" do
    attrs = %{
      request_id: "request",
      type: :attachment_download,
      conversation_id: "conversation",
      params: %{message_id: "message", attachment_index: 0}
    }

    assert {:ok, command} = Command.new(attrs)
    assert command.params == %{message_id: "message", attachment_index: 0}

    for invalid <- [
          Map.delete(attrs, :conversation_id),
          %{attrs | params: %{}},
          put_in(attrs, [:params, :message_id], ""),
          put_in(attrs, [:params, :attachment_index], -1),
          put_in(attrs, [:params, :attachment_index], 128)
        ] do
      assert {:error, _} = Command.new(invalid)
    end
  end

  property "download parameters reject arbitrary extra fields" do
    check all(
            key <- string(:alphanumeric, min_length: 1),
            key not in ["message_id", "attachment_index"]
          ) do
      assert {:error, _} =
               Command.new(%{
                 request_id: "request",
                 type: :attachment_download,
                 conversation_id: "conversation",
                 params: %{"message_id" => "message", "attachment_index" => 0, key => "untrusted"}
               })
    end
  end
end
