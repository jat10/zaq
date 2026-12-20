defmodule Zaq.Agent.Tools.Ingestion.IndexDocumentTest do
  use Zaq.DataCase, async: false
  use ExUnitProperties

  import Zaq.Ingestion.ChunkFixtures, only: [list_chunks_by_document: 1]

  alias Zaq.Accounts.People
  alias Zaq.AccountsFixtures
  alias Zaq.Agent.PromptTemplate
  alias Zaq.Agent.Tools.DataSource.DownloadDocument
  alias Zaq.Agent.Tools.General.GetJobStatus

  alias Zaq.Agent.Tools.Ingestion.{
    ChunkContent,
    ConvertDocumentToMarkdown,
    GenerateEmbeddings,
    IndexDocument,
    StoreEmbeddedChunks
  }

  alias Zaq.Agent.Tools.Workflow.LuaEval
  alias Zaq.Contracts.Record
  alias Zaq.Contracts.Record.Provenance
  alias Zaq.Embedding.Client
  alias Zaq.Engine.Workflows
  alias Zaq.Ingestion

  alias Zaq.Ingestion.{
    Chunk,
    ChunkRefresh,
    Document,
    Events,
    ExternalSource,
    IndexRequest,
    IngestChunkJob,
    IngestJob
  }

  alias Zaq.Ingestion.Python.Runner
  alias Zaq.Ingestion.TemporaryMaterializationStore
  alias Zaq.Storage
  alias Zaq.System
  alias Zaq.SystemConfigFixtures
  alias Zaq.TestSupport.{IndexingFixtures, OpenAIStub, TranscriptionFixture}

  @dimension 1536

  setup do
    SystemConfigFixtures.seed_embedding_config(%{model: "index-model", dimension: @dimension})
    :ok = Chunk.create_table(@dimension)
    user = AccountsFixtures.super_admin_fixture(%{must_change_password: false})
    %{actor: %{user_id: user.id}}
  end

  @tag timeout: 180_000
  property "indexes repeated texts in chunk order without putting payloads in job tracking", %{
    actor: actor
  } do
    check all(repetitions <- integer(9..11), max_runs: 3) do
      assert_batch_indexing(actor, repetitions)
    end
  end

  defp assert_batch_indexing(actor, repetitions) do
    markdown =
      String.duplicate("# North\n\nNorth content.\n\n# South\n\nSouth content.\n\n", repetitions)

    input = input(markdown)
    test = self()

    stub_embeddings(fn text, conn ->
      send(test, {:embedded, text})
      value = if String.starts_with?(text, "North"), do: 0.125, else: 0.25
      Req.Test.json(conn, OpenAIStub.embedding_response(@dimension, value))
    end)

    context = %{actor: actor, tool_call_id: "index", on_tool_event: &send(test, {:child, &1})}

    root = enqueue(input, context)
    refute_received {:embedded, _text}
    assert %{success: 1} = Oban.drain_queue(queue: :ingestion)
    assert %{success: count} = Oban.drain_queue(queue: :ingestion_chunks)
    assert count == 2 * repetitions
    status = status(root, context, include_completed: true)
    assert %{terminal: true, successful: true, result: %{"document_id" => id}} = status
    assert status.counts["completed"] == count + 1
    refute Jason.encode!(status) =~ "North content."
    refute Jason.encode!(status) =~ input.record.provenance_ref

    for {chunk, index} <- Enum.with_index(list_chunks_by_document(id), 1) do
      heading = if rem(index, 2) == 1, do: "North", else: "South"
      value = if rem(index, 2) == 1, do: 0.125, else: 0.25
      assert chunk.chunk_index == index
      assert chunk.section_path == [heading]
      assert chunk.content =~ "#{heading} content."
      assert chunk.embedding == Pgvector.HalfVector.new(List.duplicate(value, @dimension))
      assert is_binary(chunk.metadata["start"])
      assert_received {:embedded, text} when is_binary(text)
    end

    refute_received {:embedded, _text}

    refute_received {:child, _event}
  end

  test "resumes committed Markdown after a rate limit and refuses superseded work", %{
    actor: actor
  } do
    input = input("# First\n\nKeep this chunk.\n\n# Second\n\nRetry this chunk.")
    test = self()

    stub_embeddings(fn text, conn ->
      if String.starts_with?(text, "First") do
        Req.Test.json(conn, OpenAIStub.embedding_response(@dimension))
      else
        conn
        |> Plug.Conn.put_resp_header("retry-after", "5")
        |> Plug.Conn.put_status(429)
        |> Req.Test.json(%{"error" => "wait"})
      end
    end)

    context = %{actor: actor}
    root = enqueue(input, context)
    assert %{success: 1} = Oban.drain_queue(queue: :ingestion)
    assert %{success: 1, snoozed: 1} = Oban.drain_queue(queue: :ingestion_chunks)

    assert %{terminal: false, result: %{"document_id" => id}, details: [%{state: "scheduled"}]} =
             status(root, context)

    assert [committed] = list_chunks_by_document(id)

    stub_embeddings(fn text, conn ->
      send(test, {:embedded, text})
      Req.Test.json(conn, OpenAIStub.embedding_response(@dimension))
    end)

    assert ^root = enqueue(input, context)
    assert %{success: 1} = Oban.drain_queue(queue: :ingestion_chunks, with_scheduled: true)

    assert %{terminal: true, successful: true, result: %{"document_id" => ^id}} =
             status(root, context)

    assert_received {:embedded, "Second" <> _}
    refute_received {:embedded, _}
    assert [%{id: retained_id}, _] = list_chunks_by_document(id)
    assert retained_id == committed.id

    superseded = %{input | attempt_id: Ecto.UUID.generate()}
    superseded_root = enqueue(superseded, context)
    assert %{success: 1} = Oban.drain_queue(queue: :ingestion)
    newer_id = Ecto.UUID.generate()
    assert {:ok, ^newer_id} = ChunkRefresh.reserve(newer_id, input.record, %{actor: actor})
    Oban.drain_queue(queue: :ingestion_chunks)
    assert %{terminal: true, successful: false} = status(superseded_root, context)

    assert %{status: "failed", error: "Superseded by a newer document refresh."} =
             Repo.get!(IngestJob, superseded.attempt_id)

    refute_received {:embedded, _}
  end

  @tag :real_python
  test "queued Office indexing describes images by default and respects explicit ignore", %{
    actor: actor
  } do
    description = "The quarterly chart shows a rise in revenue"

    {_server, endpoint} =
      OpenAIStub.start!(
        fn _conn, _body -> {200, OpenAIStub.chat_completion(description)} end,
        self()
      )

    SystemConfigFixtures.seed_image_to_text_config(%{
      endpoint: endpoint,
      api_key: "office-test-key"
    })

    ignored = Map.put(office_input(), :image_handling, "ignore")
    refute indexed_office_content(ignored, actor) =~ description
    refute_received {:openai_request, _, _, _, _}

    content = indexed_office_content(office_input(), actor)
    assert_received {:openai_request, "POST", "/v1/chat/completions", "", _}
    assert content =~ description
  end

  @tag :real_python
  test "queued Office indexing without a key falls back only when descriptions are optional", %{
    actor: actor
  } do
    SystemConfigFixtures.seed_image_to_text_config()
    test = self()

    stub_embeddings(fn text, conn ->
      send(test, {:embedded, text})
      Req.Test.json(conn, OpenAIStub.embedding_response(@dimension))
    end)

    fixtures = [
      {"docx", "text between pictures must survive"},
      {"pptx", "Text and slide boundaries must survive"}
    ]

    placeholders =
      for {extension, expected} <- fixtures do
        chunks = indexed_office_chunks(office_input(extension), actor)
        stored = Enum.map_join(chunks, "\n", & &1.content)

        embedded =
          Enum.map_join(chunks, "\n", fn _ ->
            assert_received {:embedded, text}
            text
          end)

        refute_received {:embedded, _}

        assert stored =~ expected
        assert embedded =~ expected

        for {destination, text} <- [chunks: stored, embeddings: embedded],
            marker <- ["![", "data:image/", "ImageA.jpg"],
            String.contains?(text, marker) do
          {extension, destination, marker}
        end
      end

    required = Map.put(office_input(), :image_handling, "describe")
    root = enqueue(required, %{actor: actor})
    for _ <- 1..3, do: Oban.drain_queue(queue: :ingestion, with_scheduled: true)
    assert %{terminal: true, successful: false} = status(root, %{actor: actor})
    assert Repo.get!(IngestJob, required.attempt_id).error =~ "image_description_unavailable"
    assert List.flatten(placeholders) == []
  end

  test "queues standalone PNG, JPG and JPEG through Agent without starting Python", %{
    actor: actor
  } do
    runner = TranscriptionFixture.observe_calls({Runner, :run, 3})

    staging =
      TranscriptionFixture.observe_calls({TemporaryMaterializationStore, :with_original, 4})

    early_download = TranscriptionFixture.observe_calls({IndexRequest, :download, 2})
    action_download = TranscriptionFixture.observe_calls({DownloadDocument, :run, 2})

    stub_embeddings(fn _, conn ->
      Req.Test.json(conn, OpenAIStub.embedding_response(@dimension))
    end)

    prompt = "Read the visible text and keep its original order."

    assert {:ok, _} =
             PromptTemplate.update(PromptTemplate.get_by_slug("image_to_text"), %{body: prompt})

    for {name, format, admission} <- [
          {"résumé.png", :png, :materialized},
          {"scan.jpg", :jpeg, :lazy},
          {"receipt.jpeg", :jpeg, :back_office}
        ] do
      response = "Transcription for this queued image #{Ecto.UUID.generate()}"
      TranscriptionFixture.configure_image!(response, self())
      bytes = TranscriptionFixture.image_bytes(format)
      record = TranscriptionFixture.signed_disk_record!(bytes, name)
      {:call_count, downloads_before} = :erlang.trace_info(action_download, :call_count)

      root = enqueue_image(record, bytes, %{actor: actor}, admission)
      refute_received {:openai_request, _, _, _, _}

      document_id = complete(root, %{actor: actor})

      assert_received {:openai_request, "POST", "/v1/responses", "", body}
      assert body =~ prompt
      assert body =~ "data:image/#{format};base64,#{Base.encode64(bytes)}"
      refute body =~ name
      refute_received {:openai_request, _, _, _, _}

      assert [%{content: indexed_text}] = list_chunks_by_document(document_id)
      assert indexed_text =~ response
      document = Repo.get!(Document, document_id)
      assert document.content =~ "[Image: #{name}]"
      assert document.source == ExternalSource.source(record)
      refute Jason.encode!(status(root, %{actor: actor})) =~ response

      expected_downloads =
        if admission == :materialized, do: downloads_before, else: downloads_before + 1

      assert {:call_count, ^expected_downloads} = :erlang.trace_info(action_download, :call_count)
    end

    assert {:call_count, 0} = :erlang.trace_info(runner, :call_count)
    assert {:call_count, 0} = :erlang.trace_info(staging, :call_count)
    assert {:call_count, 0} = :erlang.trace_info(early_download, :call_count)
  end

  test "indexes a lazy image from an active inherited watch" do
    download = TranscriptionFixture.observe_calls({DownloadDocument, :run, 2})

    stub_embeddings(fn _, conn ->
      Req.Test.json(conn, OpenAIStub.embedding_response(@dimension))
    end)

    text = "Current watch transcription"
    TranscriptionFixture.configure_image!(text, self())

    {record, _context} =
      TranscriptionFixture.disk_record!(
        TranscriptionFixture.image_bytes(:png),
        "folder/watched.png"
      )

    assert [parent | _] = record.parent_ids
    config_id = ExternalSource.config_id(record)
    folder = "data_source/disk/#{config_id}/#{parent}"
    assert {:ok, _} = Ingestion.mark_watch_active(%{source: folder, kind: :folder}, %{})

    assert {:ok, %{root_job_id: root}} =
             Ingestion.process_data_source_changes(%{
               provider: "disk",
               config_id: config_id,
               records: [record]
             })

    assert %{success: 1} = Oban.drain_queue(queue: :ingestion)
    assert %{success: 1} = IndexingFixtures.drain_chunks()
    assert_received {:openai_request, "POST", "/v1/responses", "", _}
    assert %{status: "completed", document_id: id} = Repo.get_by!(IngestJob, root_job_id: root)
    assert [%{content: indexed_text}] = list_chunks_by_document(id)
    assert indexed_text =~ text
    assert {:call_count, 1} = :erlang.trace_info(download, :call_count)
  end

  test "a queued image with a disabled prompt fails before inference or storage", %{actor: actor} do
    TranscriptionFixture.configure_image!("Unexpected transcription", self())

    assert {:ok, _} =
             PromptTemplate.update(PromptTemplate.get_by_slug("image_to_text"), %{active: false})

    record =
      TranscriptionFixture.signed_disk_record!(
        TranscriptionFixture.image_bytes(:png),
        "private.png"
      )

    materialize = TranscriptionFixture.observe_calls({DownloadDocument, :run, 2})
    download = TranscriptionFixture.observe_calls({IndexRequest, :download, 2})
    image = %{record: record, attempt_id: Ecto.UUID.generate()}
    assert_failed_image(image, actor, :image_to_text_prompt_not_configured)
    assert {:call_count, 0} = :erlang.trace_info(download, :call_count)
    assert {:call_count, 0} = :erlang.trace_info(materialize, :call_count)
  end

  test "the worker preserves a regular Back Office reader's current source permissions" do
    user = AccountsFixtures.user_fixture(%{must_change_password: false})
    assert {:ok, person} = People.create_person(%{full_name: "Queue image reader"})
    actor = %{user_id: user.id, person_id: person.id}

    record =
      TranscriptionFixture.signed_disk_record!(
        TranscriptionFixture.image_bytes(:png),
        "shared.png"
      )

    assert {:ok, _} =
             Storage.grant_document_access(record.id, %{
               person_id: person.id,
               access_rights: ["read"]
             })

    TranscriptionFixture.configure_image!("Text permitted by the current grant", self())

    stub_embeddings(fn _, conn ->
      Req.Test.json(conn, OpenAIStub.embedding_response(@dimension))
    end)

    root = enqueue_image(record, nil, %{actor: actor}, :back_office)
    document_id = complete(root, %{actor: actor})
    assert_received {:openai_request, "POST", "/v1/responses", _, _}
    assert [%{content: indexed}] = list_chunks_by_document(document_id)
    assert indexed =~ "Text permitted by the current grant"

    root = enqueue_image(record, nil, %{actor: actor}, :back_office)
    assert {:ok, _} = Storage.replace_document_grants(record.id, [], skip_permissions: true)
    assert %{cancelled: 1} = Oban.drain_queue(queue: :ingestion)
    assert %{terminal: true, successful: false} = status(root, %{actor: actor})
    assert [%{content: ^indexed}] = list_chunks_by_document(document_id)
    refute_received {:openai_request, _, _, _, _}
  end

  test "a queued image with invalid bytes fails before inference or storage", %{actor: actor} do
    TranscriptionFixture.configure_image!("Unexpected transcription", self())
    image = image_input("private content that is not a PNG", "private.png")

    assert_failed_image(image, actor, :image_transcription_image_invalid)
  end

  test "a missing vision provider and a blank selected model fail queued images", %{actor: actor} do
    image = image_input(TranscriptionFixture.image_bytes(:png), "private.png")
    assert_failed_image(image, actor, :image_transcription_model_not_configured)

    TranscriptionFixture.configure_image!("Unexpected transcription", self())
    assert {:ok, _} = System.set_config("image_to_text.model", "", empty_values: [])
    retry = %{image | attempt_id: Ecto.UUID.generate()}
    assert_failed_image(retry, actor, :image_transcription_model_not_configured)
  end

  test "an unavailable Agent role fails queued images without indexing partial output", %{
    actor: actor
  } do
    TranscriptionFixture.configure_image!("Unexpected transcription", self())
    image = image_input(TranscriptionFixture.image_bytes(:png), "private.png")
    agent = Process.whereis(Zaq.Agent.Supervisor)
    assert Process.unregister(Zaq.Agent.Supervisor)

    try do
      assert_failed_image(image, actor, :image_transcription_unavailable)
    after
      Process.register(agent, Zaq.Agent.Supervisor)
    end
  end

  test "requires a trusted indexing actor before conversion or embedding" do
    test = self()

    for private_input <- [
          input("# Private\n\nSource content."),
          image_input(TranscriptionFixture.image_bytes(:png), "private.png")
        ] do
      assert {:error, %{details: %{reason: :unauthorized}}} =
               execute(private_input, %{
                 tool_call_id: "denied",
                 on_tool_event: &send(test, {:child, &1})
               })
    end

    refute Repo.exists?(Document)
    refute Repo.exists?(ChunkRefresh)
    refute_received {:child, _event}
    refute_received {:openai_request, _, _, _, _}
  end

  test "indexes descriptive metadata but takes ancestry only from the seal", %{actor: actor} do
    input = input("# Parent folder\n\nA searchable source.")

    {:ok, signed} =
      Provenance.seal(%{input.record | parent_ids: ["trusted-parent"]}, %{
        "provider" => "disk",
        "config_id" => "test"
      })

    edited = %{
      signed
      | parent_ids: ["forged-parent"],
        name: "display.md",
        url: "https://example.test"
    }

    stub_embeddings(fn _text, conn ->
      Req.Test.json(conn, OpenAIStub.embedding_response(@dimension))
    end)

    root = enqueue(%{input | record: edited}, %{actor: actor})
    id = complete(root, %{actor: actor})
    assert %{title: "display.md", metadata: metadata} = Repo.get!(Document, id)
    assert metadata["provider_parent_ids"] == ["trusted-parent"]
    assert metadata["provider_url"] == "https://example.test"
  end

  test "tracks storage failures and retries only the failed chunk", %{actor: actor} do
    input = input("# First\n\nKeep this chunk.\n\n# Second\n\nReject this vector.")
    context = %{actor: actor}

    stub_embeddings(fn text, conn ->
      value = if String.starts_with?(text, "First"), do: 0.125, else: 1.0e-12
      Req.Test.json(conn, OpenAIStub.embedding_response(@dimension, value))
    end)

    root = enqueue(input, context)
    assert %{success: 1} = Oban.drain_queue(queue: :ingestion)
    assert %{success: 1, failure: 1} = Oban.drain_queue(queue: :ingestion_chunks)

    assert %{result: %{"document_id" => id}, details: [%{id: child_id, state: "retryable"}]} =
             status(root, context)

    assert [%{"error" => error}] = Repo.get!(Oban.Job, child_id).errors
    assert error =~ "zero_norm_embedding"

    assert [%{chunk_index: 1, id: committed_id}] = list_chunks_by_document(id)

    stub_embeddings(fn "Second" <> _, conn ->
      Req.Test.json(conn, OpenAIStub.embedding_response(@dimension))
    end)

    assert %{success: 1} = Oban.drain_queue(queue: :ingestion_chunks, with_scheduled: true)
    assert %{successful: true} = status(root, context)

    assert [%{id: ^committed_id}, %{chunk_index: 2}] = list_chunks_by_document(id)
  end

  test "tracks conversion failure without exposing materialized content", %{actor: actor} do
    test = self()
    context = %{actor: actor, tool_call_id: "index", on_tool_event: &send(test, {:child, &1})}
    input = input("# Unsupported mode\n\nOnly the lifecycle should be traced.")

    root = enqueue(Map.put(input, :image_handling, "describe"), context)
    for _ <- 1..3, do: Oban.drain_queue(queue: :ingestion, with_scheduled: true)
    status = status(root, context)
    assert %{terminal: true, successful: false, total: 1} = status
    assert Repo.get!(IngestJob, input.attempt_id).error =~ "unsupported_image_handling"
    refute Jason.encode!(status) =~ input.record.content
    refute_received {:child, _event}
    refute Repo.exists?(Document)
  end

  test "a rate limit before storage leaves the old index readable", %{actor: actor} do
    first = input("# Previous\n\nKeep this content readable.")
    context = %{actor: actor}

    stub_embeddings(fn _text, conn ->
      Req.Test.json(conn, OpenAIStub.embedding_response(@dimension))
    end)

    root = enqueue(first, context)
    id = complete(root, context)
    assert [old_chunk] = list_chunks_by_document(id)

    next =
      input(String.duplicate("# North\n\nNorth content.\n\n# South\n\nSouth content.\n\n", 9))

    test = self()

    stub_embeddings(fn text, conn ->
      send(test, {:embedded, text})

      conn
      |> Plug.Conn.put_resp_header("retry-after", "5")
      |> Plug.Conn.put_status(429)
      |> Req.Test.json(%{"error" => "wait"})
    end)

    next_root = enqueue(next, context)
    assert %{success: 1} = Oban.drain_queue(queue: :ingestion)
    assert %{snoozed: 1} = Oban.drain_queue(queue: :ingestion_chunks, with_limit: 1)

    assert %{result: %{}, terminal: false, counts: %{"scheduled" => 1, "available" => 17}} =
             status(next_root, context)

    assert_received {:embedded, _text}
    refute_received {:embedded, _text}
    assert [^old_chunk] = list_chunks_by_document(id)

    assert {:error, %Jido.Action.Error.InvalidInputError{}} =
             execute(%{attempt_id: next.attempt_id}, context)
  end

  test "queues serialized Record inputs in a workflow without persisting payloads in status", %{
    actor: actor
  } do
    input = input("# Workflow\n\nIndexed by a workflow.")
    old_router = Application.fetch_env!(:zaq, :node_router)
    Application.put_env(:zaq, :node_router, Zaq.NodeRouter)
    on_exit(fn -> Application.put_env(:zaq, :node_router, old_router) end)

    stub_embeddings(fn _text, conn ->
      Req.Test.json(conn, OpenAIStub.embedding_response(@dimension))
    end)

    {:ok, workflow} =
      Workflows.create_workflow(%{
        name: "Index a materialized document",
        status: "active",
        nodes: [%{name: "index", module: inspect(IndexDocument), type: "action", index: 0}],
        edges: []
      })

    serialized = input |> Jason.encode!() |> Jason.decode!()

    assert {:ok, %{id: run_id, status: "completed"}} =
             Workflows.create_and_start_run(workflow, %{
               "actor" => actor,
               "assigns" => %{"input" => serialized}
             })

    assert %{status: "completed", results: %{"root_job_id" => root}, trace_events: events} =
             Workflows.get_step_run_by_name(run_id, "index")

    refute Repo.exists?(Document)
    id = complete(root, %{actor: actor})
    assert [%{content: content}] = list_chunks_by_document(id)
    assert content =~ "Indexed by a workflow."
    assert events == []
    trace = Jason.encode!(events)
    refute trace =~ "Indexed by a workflow."
    refute trace =~ input.record.provenance_ref
  end

  test "individual workflow Actions and the coordinator index equivalent chunks", %{actor: actor} do
    old_router = Application.fetch_env!(:zaq, :node_router)
    Application.put_env(:zaq, :node_router, Zaq.NodeRouter)
    on_exit(fn -> Application.put_env(:zaq, :node_router, old_router) end)

    stub_embeddings(fn text, conn ->
      value = if String.starts_with?(text, "First"), do: 0.125, else: 0.25
      Req.Test.json(conn, OpenAIStub.embedding_response(@dimension, value))
    end)

    input = input("# First\n\nFirst source text.\n\n# Second\n\nSecond source text.")
    {:ok, workflow} = Workflows.create_workflow(explicit_index_workflow(input.attempt_id))
    record = input.record |> Jason.encode!() |> Jason.decode!()
    assigns = %{"input" => %{"record" => record}}

    assert {:ok, %{id: denied_id, status: "failed"}} =
             Workflows.create_and_start_run(workflow, %{"assigns" => assigns})

    assert %{status: "failed", errors: %{"reason" => ":unauthorized"}} =
             Workflows.get_step_run_by_name(denied_id, "store")

    refute Repo.exists?(Document)

    assert {:ok, %{id: run_id, status: "completed"}} =
             Workflows.create_and_start_run(workflow, %{
               "actor" => actor,
               "assigns" => assigns
             })

    assert %{results: %{"document_id" => id, "results" => results}} =
             Workflows.get_step_run_by_name(run_id, "store")

    assert Enum.map(results, &{&1["chunk_index"], &1["status"]}) == [{1, "stored"}, {2, "stored"}]
    original = Enum.map(list_chunks_by_document(id), &comparable_chunk/1)
    assert length(original) == 2

    root = enqueue(%{input | attempt_id: Ecto.UUID.generate()}, %{actor: actor})
    assert ^id = complete(root, %{actor: actor})

    assert Enum.map(list_chunks_by_document(id), &comparable_chunk/1) == original
  end

  defp explicit_index_workflow(attempt_id) do
    select_texts = """
    local texts = {}
    for i, chunk in ipairs(data) do texts[i] = chunk.embedding_input end
    return texts
    """

    pair_chunks = """
    local items = {}
    for _, embedding in ipairs(data.embed.results) do
      if embedding.status == "ok" then
        local chunk = data.chunk.chunks[embedding.index]
        embedding.chunk_index = chunk.chunk_index
        items[#items + 1] = {chunk = chunk, embedding = embedding}
      end
    end
    return items
    """

    nodes = [
      {"convert", ConvertDocumentToMarkdown, %{}},
      {"chunk", ChunkContent, %{"format" => "markdown"}},
      {"select_texts", LuaEval, %{"code" => select_texts}},
      {"embed", GenerateEmbeddings, %{}},
      {"pair_chunks", LuaEval, %{"code" => pair_chunks}},
      {"store", StoreEmbeddedChunks, %{"attempt_id" => attempt_id}}
    ]

    edges = [
      {"convert", "chunk", %{"content" => "content"}},
      {"chunk", "select_texts", %{"data" => "chunks"}},
      {"select_texts", "embed", %{"texts" => "result"}},
      {"embed", "pair_chunks", %{"data" => "__cascade__"}},
      {"pair_chunks", "store",
       %{"items" => "result", "record" => "start.record", "markdown" => "convert.content"}}
    ]

    %{
      name: "Compose document indexing Actions",
      status: "active",
      nodes:
        nodes
        |> Enum.with_index()
        |> Enum.map(fn {{name, module, params}, index} ->
          %{name: name, module: inspect(module), params: params, type: "action", index: index}
        end),
      edges:
        Enum.map(edges, fn {from, to, mapping} ->
          %{"from" => from, "to" => to, "mapping" => mapping}
        end)
    }
  end

  defp comparable_chunk(chunk) do
    chunk
    |> Map.take([:chunk_index, :content, :section_path, :metadata, :language, :embedding])
    |> Map.update!(:metadata, &Map.delete(&1, "section_id"))
  end

  defp indexed_office_content(input, actor) do
    stub_embeddings(fn _text, conn ->
      Req.Test.json(conn, OpenAIStub.embedding_response(@dimension))
    end)

    input
    |> indexed_office_chunks(actor)
    |> Enum.map_join("\n", & &1.content)
  end

  defp indexed_office_chunks(input, actor) do
    context = %{actor: actor}

    input
    |> enqueue(context)
    |> complete(context)
    |> list_chunks_by_document()
  end

  defp office_input(extension \\ "docx") do
    name = "embedded-images.#{extension}"
    path = Path.expand("../../../../fixtures/office_images/#{name}", __DIR__)
    input(Base.encode64(File.read!(path)), name, "base64")
  end

  defp enqueue_image(record, bytes, context, admission) do
    request = %{record: record, attempt_id: Ecto.UUID.generate()}

    case admission do
      :materialized ->
        attributes = Map.put(record.attributes, "encoding", "base64")
        materialized = %{record | content: Base.encode64(bytes), attributes: attributes}

        assert {:error, %{details: %{reason: :unsupported_document_format}}} =
                 Jido.Exec.run(ConvertDocumentToMarkdown, %{record: materialized}, context,
                   timeout: 0
                 )

        enqueue(%{request | record: materialized}, context)

      :back_office ->
        event =
          Events.build_enqueue_index_document_event(request,
            actor: context.actor,
            back_office: true
          )

        assert {:ok, %{root_job_id: id}} = Zaq.NodeRouter.dispatch(event).response
        id

      :lazy ->
        enqueue(request, context)
    end
  end

  defp assert_failed_image(input, actor, reason) do
    context = %{actor: actor}
    root = enqueue(input, context)
    for _ <- 1..3, do: Oban.drain_queue(queue: :ingestion, with_scheduled: true)

    assert %{terminal: true, successful: false, total: 1} = snapshot = status(root, context)
    assert Repo.get!(IngestJob, input.attempt_id).error == "Failed after 3 attempts: #{reason}"
    private_input = input.record.content || input.record.materialization_handle
    if is_binary(private_input), do: refute(Jason.encode!(snapshot) =~ private_input)
    refute Repo.exists?(Document)
    refute Repo.exists?(IngestChunkJob)
    refute_received {:openai_request, _, _, _, _}
  end

  defp image_input(bytes, name), do: input(Base.encode64(bytes), name, "base64")

  defp input(content, name \\ "source.md", encoding \\ "utf-8") do
    record = %Record{
      id: "index-source",
      kind: :file,
      name: name,
      mime_type: MIME.from_path(name),
      content: content,
      attributes: %{"provider" => "disk", "config_id" => "test", "encoding" => encoding}
    }

    {:ok, record} =
      Provenance.seal(record, %{
        "provider" => "disk",
        "config_id" => "test",
        "source_metadata" => %{"name" => record.name}
      })

    %{record: record, attempt_id: Ecto.UUID.generate()}
  end

  defp stub_embeddings(reply) do
    Req.Test.stub(Client, fn conn ->
      {:ok, body, conn} = Plug.Conn.read_body(conn)
      reply.(Jason.decode!(body)["input"], conn)
    end)
  end

  defp execute(input, context),
    do:
      Jido.Exec.run(IndexDocument, input, Map.put(context, :node_router, Zaq.NodeRouter),
        timeout: 0,
        max_retries: 0
      )

  defp enqueue(input, context) do
    assert {:ok, %{root_job_id: id}} = execute(input, context)
    assert is_integer(id)
    id
  end

  defp complete(root, context) do
    assert %{success: 1} = Oban.drain_queue(queue: :ingestion)
    assert %{failure: 0, snoozed: 0} = Oban.drain_queue(queue: :ingestion_chunks)

    assert %{terminal: true, successful: true, result: %{"document_id" => id}} =
             status(root, context)

    id
  end

  defp status(root, context, opts \\ []) do
    assert {:ok, snapshot} =
             Jido.Exec.run(
               GetJobStatus,
               Keyword.put(opts, :root_job_id, root) |> Map.new(),
               Map.put(context, :node_router, Zaq.NodeRouter),
               timeout: 0,
               max_retries: 0
             )

    snapshot
  end
end
