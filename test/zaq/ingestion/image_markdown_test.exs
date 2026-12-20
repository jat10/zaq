defmodule Zaq.Ingestion.ImageMarkdownTest do
  use Zaq.DataCase, async: false
  use ExUnitProperties

  import Ecto.Query

  alias Zaq.Accounts.People
  alias Zaq.Agent.PromptTemplate
  alias Zaq.Agent.Tools.DataSource.DownloadDocument
  alias Zaq.Ingestion.DocumentConversion
  alias Zaq.Ingestion.RecordSource
  alias Zaq.Ingestion.TemporaryMaterializationStore
  alias Zaq.QueryRecorder
  alias Zaq.Storage
  alias Zaq.TestSupport.TranscriptionFixture

  @context %{ingestion_input: true, image_transcription_actor: %{person: %{id: 1}}}

  setup do
    TranscriptionFixture.configure_image!("Fixture description", self())
    :ok
  end

  test "local image paths are rejected before reading or inference" do
    for extension <- ~w(png jpg jpeg) do
      assert {:error, :unsupported_document_format} =
               DocumentConversion.read_file("/nonexistent/résumé.#{extension}", [])
    end

    refute_received {:openai_request, _, _, _, _}
  end

  test "rejects a persisted blank model before inference" do
    assert {:ok, _config} = Zaq.System.set_config("image_to_text.model", "", empty_values: [])

    assert {:error, :image_transcription_model_not_configured} = convert(image())
    refute_received {:openai_request, _, _, _, _}
  end

  test "invalid image bytes produce no Markdown" do
    record = %{image() | content: Base.encode64("private invalid image bytes")}
    assert {:error, :image_transcription_image_invalid} = convert(record)
    refute_received {:openai_request, _, _, _, _}
  end

  test "uses the active image prompt and looks it up once" do
    Repo.update_all(image_prompt_query(), set: [active: true, body: "Configured prompt"])
    record = image()

    {result, queries} = QueryRecorder.capture(fn -> convert(record) end)

    assert {:ok, %{content: _markdown}} = result
    assert Enum.count(queries, &(&1.source == "prompt_templates")) == 1
    assert_receive {:openai_request, "POST", "/v1/responses", _, body}
    assert body =~ "Configured prompt"
    assert body =~ "data:image/png;base64,#{record.content}"
    refute body =~ "test-vision-key"
  end

  test "missing, inactive and empty templates leave no Markdown" do
    record = image()

    Repo.update_all(image_prompt_query(), set: [active: false])
    assert_missing_prompt(record)
    Repo.update_all(image_prompt_query(), set: [active: true, body: ""])
    assert_missing_prompt(record)
    Repo.delete_all(image_prompt_query())
    assert_missing_prompt(record)
  end

  property "whitespace-only templates always fail before inference" do
    record = image()

    check all(
            chars <- list_of(member_of([" ", "\t", "\n", "\r", "\u00A0"]), min_length: 1),
            max_runs: 12
          ) do
      Repo.update_all(image_prompt_query(), set: [active: true, body: Enum.join(chars)])
      assert_missing_prompt(record)
    end
  end

  test "standalone conversion checks trusted authority before inference" do
    record = image()

    assert {:error, :unauthorized} =
             DocumentConversion.convert(%{record: record}, %{
               ingestion_input: true,
               watch_delivery: true,
               skip_permissions: true
             })

    refute_received {:openai_request, _, _, _, _}

    Repo.update_all(image_prompt_query(), set: [active: false])
    assert_missing_prompt(record)
  end

  test "image Records transcribe in memory and keep their presentation and source metadata" do
    materialize =
      TranscriptionFixture.observe_calls({TemporaryMaterializationStore, :with_original, 4})

    TranscriptionFixture.configure_image!("First" <> <<0>> <> " line\n\nSecond line", self())

    record = TranscriptionFixture.image_record(:jpeg, "/private/provider/résumé.jpeg")
    source = %{record_id: record.id, name: record.name, mime_type: record.mime_type}

    assert {:ok,
            %{
              content: "> **[Image: résumé.jpeg]**\n> First line\n>\n> Second line\n",
              name: "résumé.md",
              mime_type: "text/markdown",
              source: ^source
            }} = convert(record)

    assert_receive {:openai_request, "POST", "/v1/responses", _, body}
    assert body =~ "data:image/jpeg;base64,#{record.content}"
    refute body =~ record.name
    refute body =~ record.id
    assert {:call_count, 0} = :erlang.trace_info(materialize, :call_count)
  end

  test "image Records without a name keep their stable fallback label" do
    record = TranscriptionFixture.image_record(:png, nil)
    source = %{record_id: record.id, mime_type: record.mime_type}
    basename = Integer.to_string(:erlang.phash2(record.id), 36) <> ".png"

    assert {:ok, %{content: markdown, name: "document.md", source: ^source}} = convert(record)
    assert markdown == "> **[Image: #{basename}]**\n> Fixture description\n"
  end

  test "an image name supplies the format for nil or generic media metadata" do
    for mime_type <- [nil, "application/octet-stream"] do
      record = %{image() | mime_type: mime_type}

      assert {:ok, %{content: "> **[Image: image.png]**\n> Fixture description\n"}} =
               convert(record)

      assert_receive {:openai_request, "POST", "/v1/responses", _, body}
      assert body =~ "data:image/png;base64,#{record.content}"
    end
  end

  test "normalizes the inference MIME type without rewriting the original source" do
    mime = "image/png; charset=binary"
    record = %{image() | mime_type: mime}
    assert {:ok, %{source: %{mime_type: ^mime}}} = convert(record)
    assert_receive {:openai_request, "POST", "/v1/responses", _, body}
    assert body =~ "data:image/png;base64,#{record.content}"
  end

  test "a PNG filename cannot override an unknown specific MIME type" do
    assert {:error, :unsupported_document_format} =
             convert(%{image() | mime_type: "application/x-unknown-document"})

    refute_received {:openai_request, _, _, _, _}
  end

  test "rejects known oversized lazy images before downloading" do
    record =
      TranscriptionFixture.signed_disk_record!(
        TranscriptionFixture.image_bytes(:png),
        "large.png"
      )

    download = TranscriptionFixture.observe_calls({DownloadDocument, :run, 2})

    assert {:error, :document_too_large} =
             convert(%{record | size: RecordSource.max_input_bytes() + 1})

    assert {:call_count, 0} = :erlang.trace_info(download, :call_count)
    refute_received {:openai_request, _, _, _, _}
  end

  test "unknown and underreported lazy sizes still obey the actual byte limit" do
    key = :message_trace_artifact_max_bytes
    previous = Application.fetch_env(:zaq, key)
    bytes = TranscriptionFixture.image_bytes(:png)
    Application.put_env(:zaq, key, byte_size(bytes) - 1)

    on_exit(fn ->
      case previous do
        {:ok, value} -> Application.put_env(:zaq, key, value)
        :error -> Application.delete_env(:zaq, key)
      end
    end)

    record = TranscriptionFixture.signed_disk_record!(bytes, "private.png")
    assert {:ok, person} = People.create_person(%{full_name: "Bounded image reader"})

    assert {:ok, _} =
             Storage.grant_document_access(record.id, %{
               person_id: person.id,
               access_rights: ["read"]
             })

    context = %{@context | image_transcription_actor: %{person: %{id: person.id}}}
    download = TranscriptionFixture.observe_calls({DownloadDocument, :run, 2})

    for reported_size <- [nil, 1] do
      assert {:error, :image_transcription_image_invalid} =
               DocumentConversion.convert(%{record: %{record | size: reported_size}}, context)
    end

    assert {:call_count, 2} = :erlang.trace_info(download, :call_count)
    refute_received {:openai_request, _, _, _, _}
  end

  defp image, do: TranscriptionFixture.image_record(:png, "image.png")

  defp convert(record), do: DocumentConversion.convert(%{record: record}, @context)

  defp image_prompt_query,
    do: from(prompt in PromptTemplate, where: prompt.slug == "image_to_text")

  defp assert_missing_prompt(record) do
    assert {:error, :image_to_text_prompt_not_configured} = convert(record)
    refute_received {:openai_request, _, _, _, _}
  end
end
