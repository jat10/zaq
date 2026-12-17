defmodule Zaq.Agent.Actions.TranscriptionInputTest do
  use ExUnit.Case, async: true
  use ExUnitProperties

  alias Zaq.Agent.Actions.TranscriptionInput
  alias Zaq.Channels.Materializers.DataSourceDocument
  alias Zaq.Contracts.Record
  alias Zaq.Contracts.Record.Provenance
  alias Zaq.TestSupport.TranscriptionFixture

  @png TranscriptionFixture.image_bytes(:png)

  test "materialize rejects a non-file Record" do
    record = %Record{id: "folder-1", kind: :folder}

    assert TranscriptionInput.materialize(record, %{}, 8) == {:error, :invalid_record}
  end

  test "materialize reports a lazy file without a handle as unavailable" do
    record = %Record{
      id: "file-1",
      kind: :file,
      content: nil,
      materialization_handle: nil
    }

    assert TranscriptionInput.materialize(record, %{}, 8) == {:error, :unavailable_record}
  end

  test "decode rejects a Record without bytes" do
    record = %Record{id: "file-1", kind: :file, content: nil}

    assert TranscriptionInput.decode(record, 8) == {:error, :invalid_content}
  end

  test "signed Drive downloads enforce the caller's limit and original media type on the response" do
    image = TranscriptionFixture.image_record(:png, "note.png")
    attrs = %{"provider" => "google_drive", "config_id" => "7", "provider_record_id" => image.id}
    {:ok, handle} = DataSourceDocument.issue("google_drive", image.id, attrs)

    source = %{image | content: nil, materialization_handle: handle, attributes: attrs}
    {:ok, source} = Provenance.seal(source, attrs)

    context = %{
      node_router: Zaq.NodeRouterMock,
      materialization_mode: :signed_record,
      materialization_max_bytes: byte_size(@png)
    }

    for {mime, bytes, expected} <- [
          {"image/png", @png <> <<0>>, {:error, :file_too_large}},
          {"image/jpeg", @png, {:error, :unavailable_record}},
          {"image/png; charset=binary", @png, :ok},
          {"application/octet-stream", @png, :ok},
          {" ", @png, :ok}
        ] do
      downloaded = %{source | content: bytes, mime_type: mime, materialization_handle: nil}

      Mox.expect(Zaq.NodeRouterMock, :dispatch, fn event ->
        %{event | response: {:ok, %{record: downloaded}}}
      end)

      result = TranscriptionInput.materialize(source, context, byte_size(@png) + 1)

      case expected do
        :ok -> assert {:ok, %Record{content: @png, mime_type: "image/png"}} = result
        error -> assert result == error
      end
    end

    Mox.verify!(Zaq.NodeRouterMock)
  end

  property "the trusted materialization cap counts raw bytes and every Base64 padding length" do
    image = TranscriptionFixture.image_record(:png, "note.png")

    check all(groups <- integer(1..12), max_runs: 12) do
      for pad <- 0..2 do
        size = groups * 3 + pad
        bytes = :binary.copy(<<71>>, size)

        for {content, encoding} <- [{bytes, "binary"}, {Base.encode64(bytes), "base64"}] do
          record = %{image | content: content, attributes: %{"encoding" => encoding}}

          assert {:error, :file_too_large} =
                   TranscriptionInput.materialize(
                     record,
                     %{materialization_max_bytes: size - 1},
                     size + 2
                   )

          for allowed <- [size, size + 1] do
            assert {:ok, ^record} =
                     TranscriptionInput.materialize(
                       record,
                       %{materialization_max_bytes: allowed},
                       size + 2
                     )
          end
        end
      end
    end
  end
end
