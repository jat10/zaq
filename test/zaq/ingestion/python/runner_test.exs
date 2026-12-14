defmodule Zaq.Ingestion.Python.RunnerTest do
  use ExUnit.Case, async: false

  import ExUnit.CaptureLog

  alias Zaq.CrawlerIngestFixture
  alias Zaq.Ingestion.Python.Runner

  @moduletag capture_log: true

  test "resolves the installed executable from the dependency" do
    assert {:ok, path} = Runner.executable_path()
    assert is_binary(path)
    assert Path.type(path) == :absolute
    assert Path.basename(path) == "crawler-ingest"
    assert {:ok, version} = Runner.version()
    assert to_string(Application.spec(:crawler_ingest, :vsn)) == version
  end

  test "uses the executable override and reports missing installations" do
    CrawlerIngestFixture.override("/does/not/exist/crawler-ingest")

    assert {:error, :enoent} = Runner.executable_path()
    assert {:error, %{exit_code: :enoent, output: output}} = Runner.run("pdf-to-md")
    assert output =~ "crawler-ingest executable not found"
  end

  test "passes arguments to the selected subcommand without resolving Python on PATH" do
    path = CrawlerIngestFixture.install(%{"echo" => ~S|printf '%s\n' "$1" "$2"|})
    assert Runner.executable_path() == {:ok, path}

    old_path = System.get_env("PATH")
    System.put_env("PATH", "/no-host-path")

    try do
      assert {:ok, "first path\nsecond path"} = Runner.run("echo", ["first path", "second path"])
    after
      if old_path, do: System.put_env("PATH", old_path), else: System.delete_env("PATH")
    end
  end

  test "merges stderr into stdout and collects ordered lines, including a partial line" do
    CrawlerIngestFixture.install(%{
      "success" => "echo hello; echo stderr_line >&2; printf final"
    })

    assert {:ok, "hello\nstderr_line\nfinal"} = Runner.run("success")
  end

  test "preserves nonzero exits, output and the default empty argument list" do
    CrawlerIngestFixture.install(%{"failure" => "echo oops; exit 42"})

    assert {:error, %{exit_code: 42, output: "oops"}} = Runner.run("failure")
    assert {:error, %{exit_code: 2, output: output}} = Runner.run("unknown")
    assert output =~ "Unknown crawler-ingest command"
  end

  test "reassembles lines larger than the Port buffer" do
    CrawlerIngestFixture.install(%{"long" => "printf '%20000s' | tr ' ' x; echo"})

    assert {:ok, output} = Runner.run("long")
    assert output == String.duplicate("x", 20_000)
  end

  test "logs error and warning prefixes and returns ordinary output" do
    CrawlerIngestFixture.install(%{
      "prefix" => "echo '✗ something failed'; echo '⚠ something warned'; echo 'normal info line'"
    })

    log =
      capture_log(fn ->
        assert {:ok, output} = Runner.run("prefix")
        assert output =~ "normal info line"
      end)

    assert log =~ "[error]"
    assert log =~ "✗ something failed"
    assert log =~ "[warning]"
    assert log =~ "⚠ something warned"
  end

  test "forwards progress in order and redacts malformed events from logs and outputs" do
    CrawlerIngestFixture.install(%{
      "progress" => """
      echo normal-before
      echo 'ZAQ_PROGRESS {"stage": "image_to_text", "current": 1, "total": 2, "status": "processing", "label": "a.png"}'
      echo normal-mid
      echo 'ZAQ_PROGRESS {"stage": "image_to_text", "current": 2, "total": 2, "status": "completed"}'
      echo 'ZAQ_PROGRESS not-valid-json'
      echo 'ZAQ_PROGRESS ["valid", "but", "not", "map"]'
      echo normal-after
      """
    })

    test_pid = self()
    reporter = fn payload -> send(test_pid, {:progress, payload}) end
    {result, log} = with_log(fn -> Runner.run("progress", [], on_progress: reporter) end)
    assert {:ok, "normal-before\nnormal-mid\nnormal-after"} = result
    assert {:ok, "normal-before\nnormal-mid\nnormal-after"} = Runner.run("progress")

    assert {:ok, "normal-before\nnormal-mid\nnormal-after"} =
             Runner.run("progress", [], on_progress: :invalid)

    refute log =~ "not-valid-json"
    refute log =~ ~s(["valid", "but", "not", "map"])
    assert log =~ "discarded malformed ZAQ_PROGRESS line"

    assert_receive {:progress,
                    %{
                      "stage" => "image_to_text",
                      "current" => 1,
                      "total" => 2,
                      "status" => "processing",
                      "label" => "a.png"
                    }}

    assert_receive {:progress, %{"current" => 2, "status" => "completed"}}
    refute_receive {:progress, _}
  end

  test "delivers progress before the process exits and kills the group on timeout" do
    install_sleeper()
    owner = self()
    reporter = fn payload -> send(owner, {:progress, payload}) end
    task = Task.async(fn -> Runner.run("wait", [], timeout: 1_500, on_progress: reporter) end)

    assert_receive {:progress, %{"pid" => pid}}, 1_500
    assert Process.alive?(task.pid)
    assert {:error, %{exit_code: :timeout, output: "waiting"}} = Task.await(task)
    assert_process_stops(pid)
  end

  test "kills the converter group when its owner is cancelled" do
    install_sleeper()
    owner = self()
    reporter = fn payload -> send(owner, {:progress, payload}) end
    worker = spawn(fn -> Runner.run("wait", [], on_progress: reporter) end)

    assert_receive {:progress, %{"pid" => pid}}, 1_000
    Process.exit(worker, :kill)
    assert_process_stops(pid)
  end

  defp install_sleeper do
    CrawlerIngestFixture.install(%{
      "wait" => """
      echo waiting
      printf 'ZAQ_PROGRESS {"pid": %s}\n' "$$"
      sleep 30
      """
    })
  end

  defp assert_process_stops(pid, attempts \\ 50)

  defp assert_process_stops(pid, 0) do
    assert {_, code} = System.cmd("/bin/kill", ["-0", to_string(pid)], stderr_to_stdout: true)
    assert code != 0
  end

  defp assert_process_stops(pid, attempts) do
    case System.cmd("/bin/kill", ["-0", to_string(pid)], stderr_to_stdout: true) do
      {_, 0} ->
        Process.sleep(10)
        assert_process_stops(pid, attempts - 1)

      {_, _} ->
        :ok
    end
  end
end
