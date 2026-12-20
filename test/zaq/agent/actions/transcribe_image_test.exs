defmodule Zaq.Agent.Actions.TranscribeImageTest do
  use Zaq.DataCase, async: false
  use ExUnitProperties

  alias Zaq.Accounts.People
  alias Zaq.Agent.Actions.TranscribeImage
  alias Zaq.Agent.Actions.TranscriptionInput
  alias Zaq.Agent.Events
  alias Zaq.Agent.Executor
  alias Zaq.Agent.Tools.DataSource.DownloadDocument
  alias Zaq.Agent.Tools.Registry
  alias Zaq.Contracts.Record
  alias Zaq.Contracts.Record.Provenance
  alias Zaq.Engine.Messages.Incoming
  alias Zaq.Engine.Workflows
  alias Zaq.Event
  alias Zaq.Storage
  alias Zaq.TestSupport.{IntegrationAgent, OpenAIStub, ToolCallingLLMStub, TranscriptionFixture}

  alias Zaq.TestSupport.TranscriptionFixture.LocalRouter

  @png TranscriptionFixture.image_bytes(:png)
  @jpeg TranscriptionFixture.image_bytes(:jpeg)
  @gif87a Base.decode64!("R0lGODdhAQABAIABAAAAAP///ywAAAAAAQABAAACAkQBADs=")
  @gif89a Base.decode64!("R0lGODlhAQABAPAAAP///wAAACH5BAAAAAAALAAAAAABAAEAAAICRAEAOw==")
  @webp Base.decode64!("UklGRiQAAABXRUJQVlA4IBgAAAAwAQCdASoBAAEAAgA0JaQAA3AA/vuUAAA=")
  @prompt " Extract only visible text.\nPreserve line breaks. "
  @model "gpt-4.1-mini"
  @ingestion_prompt "Private image transcription prompt"
  @ingestion_actor %{person: %{id: 123}}

  defmodule SmallImageConfig do
    def get(:zaq, :message_trace_artifact_max_bytes, _default), do: 67
    def get(app, key, default), do: Application.get_env(app, key, default)
  end

  defmodule RaisingImageConfig do
    def get(:zaq, :message_trace_artifact_max_bytes, _default),
      do: raise("PRIVATE_IMAGE_CONFIG_SENTINEL")

    def get(app, key, default), do: Application.get_env(app, key, default)
  end

  defmodule ExactImageLimitConfig do
    def get(:zaq, :message_trace_artifact_max_bytes, _default), do: 68
  end

  test "non-map input passes through pre-validation and is rejected by public execution" do
    input = :not_image_params

    assert {:ok, ^input} = TranscribeImage.on_before_validate_params(input)

    assert {:error, %Jido.Action.Error.InvalidInputError{}} =
             Jido.Exec.run(TranscribeImage, input, %{})
  end

  test "an unexpected trusted config exception is sanitized" do
    assert {:error,
            %Jido.Action.Error.ExecutionFailureError{
              message: "image_transcription_request_failed",
              details: %{retry: false}
            } = error} =
             Jido.Exec.run(
               TranscribeImage,
               %{record: image_record(), prompt: @prompt},
               %{config: RaisingImageConfig}
             )

    refute inspect(error) =~ "PRIVATE_IMAGE_CONFIG_SENTINEL"
  end

  test "the registered tool redeems a lazy Record and sends the exact prompt and image" do
    configure_vision!("First line\nSecond line")
    {record, context} = TranscriptionFixture.disk_record!(@png, "note.png")

    assert {:ok, [tool]} = Registry.resolve_modules(["general.transcribe_image"])
    assert tool == TranscribeImage

    for input <- [
          Jason.decode!(Jason.encode!(record)),
          %{"materialization_handle" => record.materialization_handle}
        ] do
      assert {:ok, %{text: "First line\nSecond line"}} =
               Jido.Exec.run(tool, %{"record" => input, "prompt" => @prompt}, context)

      assert_received {:openai_request, "POST", "/v1/responses", "", body}

      assert %{
               "model" => @model,
               "input" => [
                 %{
                   "role" => "user",
                   "content" => [
                     %{"type" => "input_text", "text" => @prompt},
                     %{"type" => "input_image", "image_url" => data_url}
                   ]
                 }
               ]
             } = Jason.decode!(body)

      assert data_url == "data:image/png;base64,#{Base.encode64(@png)}"
    end
  end

  test "trusted binary and base64 Records work without a download" do
    configure_vision!("A small image")

    for record <- [
          image_record(),
          %{image_record() | content: Base.encode64(@png), attributes: %{"encoding" => "base64"}}
        ] do
      assert {:ok, %{text: "A small image"}} =
               Jido.Exec.run(
                 TranscribeImage,
                 %{record: record, prompt: "Describe the image"},
                 %{}
               )

      assert_received {:openai_request, "POST", "/v1/responses", "", body}
      assert body =~ Base.encode64(@png)
    end
  end

  test "sends each supported image format with its original bytes and MIME type" do
    configure_vision!("A small image")

    for {name, mime_type, bytes} <- [
          {"note.png", "image/png", @png},
          {"note.jpg", "image/jpeg", @jpeg},
          {"note-87a.gif", "image/gif", @gif87a},
          {"note-89a.gif", "image/gif", @gif89a},
          {"note.webp", "image/webp", @webp}
        ] do
      record = %{image_record() | name: name, mime_type: mime_type, content: bytes}

      assert {:ok, %{text: "A small image"}} =
               Jido.Exec.run(TranscribeImage, %{record: record, prompt: @prompt}, %{})

      assert_received {:openai_request, "POST", "/v1/responses", "", body}

      assert %{
               "input" => [
                 %{
                   "content" => [
                     %{"type" => "input_text", "text" => @prompt},
                     %{"type" => "input_image", "image_url" => data_url}
                   ]
                 }
               ]
             } = Jason.decode!(body)

      assert data_url == "data:#{mime_type};base64,#{Base.encode64(bytes)}"
    end
  end

  test "rejects mismatched and unsupported MIME types without requesting inference" do
    configure_vision!("Do not send")

    for mime_type <- ["image/jpeg", "image/svg+xml"] do
      record = %{image_record() | mime_type: mime_type}

      assert {:error, %{message: "image_transcription_image_invalid"}} =
               Jido.Exec.run(TranscribeImage, %{record: record, prompt: @prompt}, %{})
    end

    refute_received {:openai_request, _, _, _, _}
  end

  test "an enabled agent can transcribe an attachment using its opaque handle alias" do
    configure_vision!("Sign says OPEN")
    {record, _context} = TranscriptionFixture.disk_record!(@png, "sign.png")
    {:ok, record} = Provenance.seal(record)
    person = grant_access(record)

    handler =
      ToolCallingLLMStub.handler(
        routes: [
          %{
            match: fn _ -> true end,
            tool: "transcribe_image",
            arguments: fn message ->
              [_, attachments] = String.split(message, "Attachments:\n", parts: 2)

              [metadata] =
                attachments |> String.split("\n\n[Input context:") |> hd() |> Jason.decode!()

              %{record: metadata, prompt: @prompt}
            end
          }
        ],
        final_response: "The sign says OPEN."
      )

    {_pid, endpoint} = OpenAIStub.start!(handler, self())
    scope = "image-tool-#{Ecto.UUID.generate()}"

    agent =
      IntegrationAgent.create!(endpoint, scope, "Transcribe the image", [
        "general.transcribe_image"
      ])

    incoming = %Incoming{
      content: "What does this sign say?",
      channel_id: scope,
      provider: :web,
      person: person,
      attachments: [record]
    }

    assert Executor.run(incoming, agent_id: to_string(agent.id), scope: scope).body ==
             "The sign says OPEN."

    assert_received {:llm_tool_result, "transcribe_image",
                     %{"ok" => true, "result" => %{"text" => "Sign says OPEN"}}}
  end

  test "a resumed workflow passes the saved image Record and prompt to the Action" do
    configure_vision!("A small image")
    {record, _context} = TranscriptionFixture.disk_record!(@png, "note.png")
    person = grant_access(record)
    original_router = Application.fetch_env!(:zaq, :node_router)
    Application.put_env(:zaq, :node_router, Zaq.NodeRouter)
    on_exit(fn -> Application.put_env(:zaq, :node_router, original_router) end)

    assert {:ok, workflow} =
             Workflows.create_workflow(%{
               name: "Download and describe an image",
               status: "active",
               nodes: [
                 %{
                   name: "download",
                   type: "action",
                   module: "Zaq.Agent.Tools.DataSource.DownloadDocument",
                   index: 0,
                   params: %{}
                 },
                 %{
                   name: "approve_image",
                   type: "action",
                   module: "Zaq.Engine.Workflows.Steps.HumanInTheLoop",
                   index: 1,
                   params: %{}
                 },
                 %{
                   name: "describe",
                   type: "action",
                   module: "Zaq.Agent.Actions.TranscribeImage",
                   index: 2,
                   params: %{"prompt" => @prompt}
                 }
               ],
               edges: [
                 %{from: "download", to: "approve_image"},
                 %{
                   from: "approve_image",
                   to: "describe",
                   mapping: %{"record" => "download.record"}
                 }
               ]
             })

    event =
      Event.new(%{}, :engine, actor: %{person: %{id: person.id}})
      |> Map.put(:assigns, %{input: %{materialization_handle: record.materialization_handle}})

    assert {:ok, %{status: "waiting", id: run_id}} =
             Workflows.create_and_start_run(workflow, event)

    refute_received {:openai_request, _, _, _, _}

    assert {:ok, %{status: "deleted"}} =
             Storage.delete_document(
               %{"file_id" => record.id, "config_id" => record.attributes["config_id"]},
               skip_permissions: true
             )

    run = Workflows.get_run!(run_id)
    approval = Workflows.get_pending_approval(run_id)
    assert {:ok, %{status: "completed"}} = Workflows.approve_step(run, approval, %{}, nil)

    assert %{status: "completed", results: %{"text" => "A small image"}, trace_events: []} =
             Workflows.get_step_run_by_name(run_id, "describe")

    assert_received {:openai_request, "POST", "/v1/responses", "", body}
    assert body =~ Base.encode64(@png)
    assert body =~ Jason.encode!(@prompt)
  end

  test "an anonymous caller cannot redeem a restricted Disk image" do
    configure_vision!("Do not disclose")
    {record, context} = TranscriptionFixture.disk_record!(@png, "private.png")

    assert {:error, %{message: "image_transcription_record_unavailable"}} =
             Jido.Exec.run(
               TranscribeImage,
               %{
                 record: %{materialization_handle: record.materialization_handle},
                 prompt: @prompt
               },
               Map.delete(context, :skip_permissions)
             )

    refute_received {:openai_request, _, _, _, _}
  end

  test "rejects serialized bytes, blank prompts, disguised files and malformed encoding" do
    configure_vision!("Do not send")

    for record <- [
          Jason.decode!(Jason.encode!(%{image_record() | content: Base.encode64(@png)})),
          %{image_record() | content: "not a PNG"},
          %{image_record() | content: "?", attributes: %{"encoding" => "base64"}}
        ] do
      assert {:error, _} =
               Jido.Exec.run(TranscribeImage, %{record: record, prompt: @prompt}, %{})
    end

    assert {:error, %Jido.Action.Error.InvalidInputError{}} =
             Jido.Exec.run(TranscribeImage, %{record: image_record(), prompt: " \n\t"}, %{})

    refute_received {:openai_request, _, _, _, _}
  end

  test "rejects decoded images above the configured byte limit" do
    configure_vision!("Do not send")

    record = %{
      image_record()
      | content: Base.encode64(@png),
        attributes: %{"encoding" => "base64"}
    }

    assert {:error, %{message: "image_transcription_image_invalid"}} =
             Jido.Exec.run(TranscribeImage, %{record: record, prompt: @prompt}, %{
               config: SmallImageConfig
             })

    refute_received {:openai_request, _, _, _, _}
  end

  test "an oversized lazy Disk image is invalid without inference" do
    configure_vision!("Must not infer")
    {record, context} = TranscriptionFixture.disk_record!(@png, "oversize.png")

    assert byte_size(@png) == 68

    assert {:error,
            %Jido.Action.Error.ExecutionFailureError{
              message: "image_transcription_image_invalid",
              details: %{retry: false}
            }} =
             Jido.Exec.run(
               TranscribeImage,
               %{
                 record: %{materialization_handle: record.materialization_handle},
                 prompt: @prompt
               },
               Map.put(context, :config, SmallImageConfig)
             )

    refute_received {:openai_request, _, _, _, _}
  end

  test "accepts an image exactly at the configured byte limit" do
    configure_vision!("A small image")
    assert byte_size(@png) == 68
    encoded = Base.encode64(@png)
    record = %{image_record() | content: encoded, attributes: %{"encoding" => "base64"}}

    assert {:ok, %{text: "A small image"}} =
             Jido.Exec.run(TranscribeImage, %{record: record, prompt: @prompt}, %{
               config: ExactImageLimitConfig
             })

    assert_received {:openai_request, "POST", "/v1/responses", "", body}
    assert body =~ encoded
  end

  test "reports missing vision configuration before requesting the image" do
    assert {:error, %{message: "image_transcription_model_not_configured"}} =
             Jido.Exec.run(TranscribeImage, %{record: image_record(), prompt: @prompt}, %{})
  end

  test "provider failures are sanitized and are not retried" do
    start_vision(fn _, _ -> {503, %{error: %{message: "private provider detail"}}} end)

    assert {:error, %{message: "image_transcription_request_failed", details: %{retry: false}}} =
             Jido.Exec.run(TranscribeImage, %{record: image_record(), prompt: @prompt}, %{})

    assert_received {:openai_request, _, _, _, _}
    refute_received {:openai_request, _, _, _, _}
  end

  test "blank model output fails the Action" do
    configure_vision!("  \n")

    assert {:error, %{message: "image_transcription_response_invalid"}} =
             Jido.Exec.run(TranscribeImage, %{record: image_record(), prompt: @prompt}, %{})
  end

  test "truncated text and model refusals fail the Action" do
    for {content, overrides} <- [
          {%{type: "output_text", text: "Partial text"},
           %{status: "incomplete", incomplete_details: %{reason: "max_output_tokens"}}},
          {%{type: "refusal", refusal: "Private refusal text"}, %{}}
        ] do
      start_vision(fn _, _ -> {200, vision_response(content, overrides)} end)

      assert {:error,
              %Jido.Action.Error.ExecutionFailureError{
                message: "image_transcription_response_invalid",
                details: details
              }} = Jido.Exec.run(TranscribeImage, %{record: image_record(), prompt: @prompt}, %{})

      assert details == %{retry: false}
      assert_received {:openai_request, _, _, _, _}
      refute_received {:openai_request, _, _, _, _}
    end
  end

  property "arbitrary paths cannot stand in for canonical image Records" do
    check all(path <- string(:printable, min_length: 1)) do
      assert {:error, %Jido.Action.Error.InvalidInputError{}} =
               Jido.Exec.run(TranscribeImage, %{record: "/#{path}.png", prompt: @prompt}, %{})
    end
  end

  describe "confidential ingestion events" do
    setup do
      :ok = Phoenix.PubSub.subscribe(Zaq.PubSub, "node_router:events")
    end

    test "transcribes trusted PNG and JPEG Records without broadcasting the event" do
      start_vision(fn conn, _body ->
        assert Plug.Conn.get_req_header(conn, "authorization") == ["Bearer test-vision-key"]
        {200, vision_response(%{type: "output_text", text: "Read from the image"})}
      end)

      download = TranscriptionFixture.observe_calls({DownloadDocument, :run, 2})

      for format <- [:png, :jpeg] do
        record = event_record(format)
        bytes = record.content

        record =
          if format == :jpeg do
            %{record | content: Base.encode64(bytes), attributes: %{"encoding" => "base64"}}
          else
            record
          end

        event = Events.build_transcribe_image_event(record, @ingestion_prompt, @ingestion_actor)

        assert event.actor == @ingestion_actor
        assert event.request == %{record: record, prompt: @ingestion_prompt}
        assert event.opts == [action: :transcribe_image, confidential: true]

        assert %Event{request: nil, response: {:ok, %{text: "Read from the image"}}} =
                 LocalRouter.dispatch(event)

        assert_receive {:openai_request, "POST", "/v1/responses", _, body}
        assert body =~ @ingestion_prompt
        assert body =~ "data:#{record.mime_type};base64,#{Base.encode64(bytes)}"

        trace_id = event.trace_id
        refute_received {:node_router_event, %Event{trace_id: ^trace_id}}
      end

      assert {:call_count, 0} = :erlang.trace_info(download, :call_count)
    end

    test "the event accepts valid GIF and WebP images supported by the Action" do
      configure_vision!("Recognized text")

      for {mime, bytes} <- [{"image/gif", @gif89a}, {"image/webp", @webp}] do
        record = %{image_record() | mime_type: mime, content: bytes}
        event = Events.build_transcribe_image_event(record, @ingestion_prompt, @ingestion_actor)

        assert %Event{request: nil, response: {:ok, %{text: "Recognized text"}}} =
                 LocalRouter.dispatch(event)

        assert_receive {:openai_request, _, _, _, body}
        assert body =~ "data:#{mime};base64,#{Base.encode64(bytes)}"
      end
    end

    test "redeems a signed lazy image once with the current reader's authority" do
      configure_vision!("Authorized image text")
      record = TranscriptionFixture.signed_disk_record!(@png, "private.png")
      actor = %{person: %{id: grant_access(record).id}}
      download = TranscriptionFixture.observe_calls({DownloadDocument, :run, 2})
      event = Events.build_transcribe_image_event(record, @ingestion_prompt, actor)

      assert %Event{request: nil, response: {:ok, %{text: "Authorized image text"}}} =
               LocalRouter.dispatch(event)

      assert {:call_count, 1} = :erlang.trace_info(download, :call_count)
      assert_received {:openai_request, "POST", "/v1/responses", "", body}
      assert body =~ Base.encode64(@png)
      refute body =~ record.materialization_handle
      refute body =~ record.name
      refute_received {:node_router_event, %Event{opts: [{:action, :materialize_document} | _]}}
    end

    test "signed Record materialization refuses a detached handle" do
      record = TranscriptionFixture.signed_disk_record!(@png, "private.png")
      download = TranscriptionFixture.observe_calls({DownloadDocument, :run, 2})

      assert {:error, :invalid_record} =
               TranscriptionInput.materialize(
                 %{materialization_handle: record.materialization_handle},
                 %{materialization_mode: :signed_record},
                 byte_size(@png)
               )

      assert {:call_count, 0} = :erlang.trace_info(download, :call_count)
    end

    test "rejects inaccessible or mismatched lazy images and forged watch authority" do
      configure_vision!("Must not infer")
      record = TranscriptionFixture.signed_disk_record!(@png, "private.png")
      other = TranscriptionFixture.signed_disk_record!(@png, "other.png")
      person = grant_access(record)
      actor = %{person: %{id: person.id}}
      watch = %{kind: :system, subject: "ingestion:watch"}

      assert {:ok, _} =
               Storage.grant_document_access(other.id, %{
                 person_id: person.id,
                 access_rights: ["read"]
               })

      for {candidate, identity, reason} <- [
            {record, @ingestion_actor, :image_transcription_record_unavailable},
            {%{record | provenance_ref: nil}, actor, :image_transcription_record_unavailable},
            {%{record | materialization_handle: other.materialization_handle}, actor,
             :image_transcription_record_unavailable},
            {%{record | mime_type: "image/jpeg"}, actor, :image_transcription_record_unavailable},
            {record, watch, :unauthorized}
          ] do
        event = Events.build_transcribe_image_event(candidate, @ingestion_prompt, identity)
        event = %{event | assigns: %{watch_delivery: true, skip_permissions: true}}

        assert %Event{request: nil, response: {:error, ^reason}} = LocalRouter.dispatch(event)
      end

      refute_received {:openai_request, _, _, _, _}
    end

    test "explicit bypass cannot elevate an unrelated system actor or an ordinary reader" do
      configure_vision!("Must not infer")
      record = TranscriptionFixture.signed_disk_record!(@png, "private.png")

      for {actor, reason} <- [
            {%{kind: :system, subject: "other"}, :unauthorized},
            {@ingestion_actor, :image_transcription_record_unavailable}
          ] do
        event =
          Events.build_transcribe_image_event(record, @ingestion_prompt, actor,
            skip_permissions: true
          )

        assert %Event{request: nil, response: {:error, ^reason}} = LocalRouter.dispatch(event)
      end

      refute_received {:openai_request, _, _, _, _}
    end

    test "global Action debug logging omits confidential input and output" do
      configure_vision!("Private transcription output")

      event =
        Events.build_transcribe_image_event(
          event_record(:png),
          @ingestion_prompt,
          @ingestion_actor
        )

      previous_logger_level = Logger.level()
      previous_action_level = Application.get_env(:jido_action, :default_log_level)

      Logger.configure(level: :debug)
      Application.put_env(:jido_action, :default_log_level, :debug)

      try do
        log =
          ExUnit.CaptureLog.capture_log([level: :debug], fn ->
            assert %Event{response: {:ok, %{text: "Private transcription output"}}} =
                     LocalRouter.dispatch(event)
          end)

        refute log =~ @ingestion_prompt
        refute log =~ "Private transcription output"
        refute log =~ "test-vision-key"
      after
        Logger.configure(level: previous_logger_level)

        if previous_action_level do
          Application.put_env(:jido_action, :default_log_level, previous_action_level)
        else
          Application.delete_env(:jido_action, :default_log_level)
        end
      end
    end

    test "rejects public envelopes, serialized materializations, and unsupported requests" do
      configure_vision!("Recognized text")

      event =
        Events.build_transcribe_image_event(
          event_record(:png),
          @ingestion_prompt,
          @ingestion_actor
        )

      for rejected <- [
            %{event | opts: [action: :transcribe_image]},
            put_in(event.request.record, Map.from_struct(event.request.record)),
            put_in(event.request.record.kind, :folder),
            put_in(event.request.prompt, " \n\t"),
            put_in(event.request[:skip_permissions], true)
          ] do
        assert %Event{request: nil, response: {:error, :invalid_image_transcription_request}} =
                 LocalRouter.dispatch(rejected)
      end

      assert %Event{request: nil, response: {:error, :image_transcription_record_unavailable}} =
               LocalRouter.dispatch(put_in(event.request.record.content, nil))

      assert %Event{request: nil, response: {:error, :image_transcription_image_invalid}} =
               LocalRouter.dispatch(put_in(event.request.record.mime_type, "image/gif"))

      refute_received {:openai_request, _, _, _, _}
    end

    property "absent identity or arbitrary system subjects never authorize transcription" do
      configure_vision!("Recognized text")

      base =
        Events.build_transcribe_image_event(
          event_record(:png),
          @ingestion_prompt,
          @ingestion_actor
        )

      check all(subject <- string(:alphanumeric, min_length: 1)) do
        for actor <- [nil, %{user_id: 123}, %{kind: :system, subject: subject}] do
          event = %{base | actor: actor, assigns: %{watch_delivery: true, skip_permissions: true}}

          assert %Event{response: {:error, :unauthorized}} = LocalRouter.dispatch(event)
        end
      end

      refute_received {:openai_request, _, _, _, _}
    end

    test "a trusted caller can lower the image limit before inference" do
      configure_vision!("Must not infer")
      record = event_record(:png)

      for {limit, reason} <- [
            {byte_size(record.content) - 1, :image_transcription_image_invalid},
            {0, :invalid_image_transcription_request},
            {"1", :invalid_image_transcription_request}
          ] do
        event =
          Events.build_transcribe_image_event(record, @ingestion_prompt, @ingestion_actor,
            materialization_max_bytes: limit
          )

        assert %Event{request: nil, response: {:error, ^reason}} = LocalRouter.dispatch(event)
      end

      refute_received {:openai_request, _, _, _, _}
    end

    test "rejects bad signatures and images beyond the configured limit without inference" do
      configure_vision!("Recognized text")
      previous = Application.get_env(:zaq, :message_trace_artifact_max_bytes)
      on_exit(fn -> restore_image_limit(previous) end)

      record = event_record(:png)
      invalid = %{record | content: "private invalid image bytes"}

      assert %Event{response: {:error, :image_transcription_image_invalid}} =
               LocalRouter.dispatch(
                 Events.build_transcribe_image_event(invalid, @ingestion_prompt, @ingestion_actor)
               )

      Application.put_env(:zaq, :message_trace_artifact_max_bytes, byte_size(record.content) - 1)

      assert %Event{response: {:error, :image_transcription_image_invalid}} =
               LocalRouter.dispatch(
                 Events.build_transcribe_image_event(record, @ingestion_prompt, @ingestion_actor)
               )

      refute_received {:openai_request, _, _, _, _}
    end

    test "returns a fixed error for a refusal without revealing provider output" do
      start_vision(fn _conn, _body ->
        {200, vision_response(%{type: "refusal", refusal: "private refusal"})}
      end)

      event =
        Events.build_transcribe_image_event(
          event_record(:png),
          @ingestion_prompt,
          @ingestion_actor
        )

      assert %Event{request: nil, response: {:error, :image_transcription_response_invalid}} =
               LocalRouter.dispatch(event)

      assert_receive {:openai_request, "POST", "/v1/responses", _, _}
      refute_received {:openai_request, _, _, _, _}

      refute_received {:node_router_event,
                       %Event{opts: [action: :transcribe_image, confidential: true]}}
    end

    test "the provider deadline returns a safe timeout without retrying" do
      start_vision(fn _conn, _body ->
        receive do
          :release -> {200, vision_response(%{type: "output_text", text: "Late response"})}
        after
          35_000 -> {200, vision_response(%{type: "output_text", text: "Late response"})}
        end
      end)

      assert %Event{response: {:error, :image_transcription_timeout}} =
               LocalRouter.dispatch(
                 Events.build_transcribe_image_event(
                   event_record(:png),
                   @ingestion_prompt,
                   @ingestion_actor
                 )
               )

      assert_receive {:openai_request, "POST", "/v1/responses", _, _}
      refute_received {:openai_request, _, _, _, _}
    end
  end

  defp event_record(format) do
    %{
      image_record()
      | mime_type: "image/#{format}",
        content: TranscriptionFixture.image_bytes(format),
        attributes: %{"encoding" => "binary"}
    }
  end

  defp restore_image_limit(nil),
    do: Application.delete_env(:zaq, :message_trace_artifact_max_bytes)

  defp restore_image_limit(value),
    do: Application.put_env(:zaq, :message_trace_artifact_max_bytes, value)

  defp image_record do
    %Record{id: "image", kind: :file, name: "note.png", mime_type: "image/png", content: @png}
  end

  defp grant_access(record) do
    {:ok, person} = People.create_person(%{full_name: "Image reader #{Ecto.UUID.generate()}"})

    {:ok, _} =
      Storage.grant_document_access(record.id, %{person_id: person.id, access_rights: ["read"]})

    person
  end

  defp configure_vision!(text) do
    start_vision(fn conn, _body ->
      assert Plug.Conn.get_req_header(conn, "authorization") == ["Bearer test-vision-key"]

      {200, vision_response(%{type: "output_text", text: text})}
    end)
  end

  defp vision_response(content, overrides \\ %{}),
    do: Map.merge(TranscriptionFixture.image_response(content), overrides)

  defp start_vision(handler) do
    TranscriptionFixture.configure_image!(handler, self())
  end
end
