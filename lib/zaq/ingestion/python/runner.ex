defmodule Zaq.Ingestion.Python.Runner do
  @moduledoc """
  Runs the packaged crawler-ingest CLI and streams converter output over a Port.
  """

  require Logger

  # 30 minutes — image_to_text can be slow for large PDFs
  @timeout_ms 1_800_000
  # macOS can verify newly extracted native libraries on the first launch.
  @version_timeout_ms 30_000

  # Prefix the Python scripts use to mark machine-readable progress lines. Lines
  # starting with this token carry a JSON payload and are forwarded to the
  # `:on_progress` callback instead of being logged as ordinary output.
  @progress_sentinel "ZAQ_PROGRESS "

  @doc """
  Run a crawler-ingest subcommand with the given arguments.
  Streams stdout/stderr line-by-line to Logger in real time.

  ## Options

    * `:on_progress` - 1-arity function invoked with the decoded JSON map for
      every `ZAQ_PROGRESS` line the converter emits. Defaults to a no-op.
    * `:timeout` - maximum idle time between output or exit, in milliseconds.

  ## Examples

      Runner.run("pipeline", ["report.pdf"])
      # => {:ok, output} | {:error, %{exit_code: code, output: output}}

      Runner.run("image-to-text", args, on_progress: &handle/1)

  """
  @spec run(String.t(), [String.t()], keyword()) :: {:ok, String.t()} | {:error, term()}
  def run(command, args \\ [], opts \\ []) do
    on_progress = normalize_on_progress(opts[:on_progress])
    timeout = Keyword.get(opts, :timeout, @timeout_ms)

    Logger.info("[Python.Runner] Starting: #{command}")

    case executable_path() do
      {:error, :enoent} ->
        Logger.error("[Python.Runner] crawler-ingest executable not found")

        {:error,
         %{
           exit_code: :enoent,
           output: "crawler-ingest executable not found. Rebuild the release."
         }}

      {:ok, executable} ->
        open(executable, [command | args], on_progress, timeout)
    end
  end

  @doc "Returns the installed converter version reported by the executable."
  def version do
    case run("--version", [], timeout: @version_timeout_ms) do
      {:ok, "crawler-ingest " <> version} ->
        case Version.parse(version) do
          {:ok, _} -> {:ok, version}
          :error -> {:error, "crawler-ingest returned an invalid version"}
        end

      {:ok, _} ->
        {:error, "crawler-ingest returned an invalid version"}

      {:error, %{exit_code: :enoent, output: message}} ->
        {:error, message}

      {:error, %{exit_code: code, output: output}} when output != "" ->
        {:error, "crawler-ingest version check failed (#{code}): #{String.trim(output)}"}

      {:error, %{exit_code: code}} ->
        {:error, "crawler-ingest version check failed (#{code})"}
    end
  end

  @doc "Resolves the converter installed in the dependency's OTP priv directory."
  def executable_path do
    case Application.get_env(:zaq, __MODULE__, [])[:executable] do
      path when is_binary(path) ->
        case System.find_executable(path) do
          nil -> {:error, :enoent}
          executable -> {:ok, executable}
        end

      nil ->
        CrawlerIngest.executable_path()
    end
  end

  defp open(executable, args, on_progress, timeout) do
    port =
      Port.open({:spawn_executable, executable}, [
        :binary,
        :exit_status,
        {:args, args},
        :stderr_to_stdout
      ])

    case Port.info(port, :os_pid) do
      {:os_pid, pid} ->
        owner = self()
        watcher = spawn(fn -> watch_owner(owner, pid) end)

        try do
          collect_output(port, "", [], on_progress, timeout)
        after
          if Port.info(port) do
            terminate_group(pid)
            close_port(port)
          end

          send(watcher, {:finished, owner})
        end

      nil ->
        collect_output(port, "", [], on_progress, timeout)
    end
  rescue
    error in ErlangError ->
      case error.original do
        reason when reason in [:enoent, :eacces, :enoexec] ->
          {:error, %{exit_code: reason, output: "Could not start crawler-ingest (#{reason})"}}

        _ ->
          reraise error, __STACKTRACE__
      end
  end

  defp watch_owner(owner, pid) do
    monitor = Process.monitor(owner)

    receive do
      {:finished, ^owner} -> :ok
      {:DOWN, ^monitor, :process, ^owner, _reason} -> terminate_group(pid)
    end
  end

  defp terminate_group(pid) do
    # Closing a Port leaves its OS process alive. The port driver starts the
    # converter in its own process group, which also contains Java and nested steps.
    System.cmd("/bin/kill", ["-KILL", "--", "-#{pid}"], stderr_to_stdout: true)
    :ok
  end

  defp close_port(port) do
    Port.close(port)
  rescue
    ArgumentError -> :ok
  end

  defp collect_output(port, partial, lines, on_progress, timeout) do
    receive do
      {^port, {:data, chunk}} ->
        # The line-mode port driver can discard a short final line without a
        # newline. Split the byte stream here so the exit path can flush it.
        {complete, partial} =
          (partial <> chunk) |> :binary.split("\n", [:global]) |> Enum.split(-1)

        lines = Enum.reduce(complete, lines, &keep_line(&1, &2, on_progress))
        collect_output(port, hd(partial), lines, on_progress, timeout)

      {^port, {:exit_status, 0}} ->
        output = format_output(partial, lines, on_progress)
        Logger.info("[Python.Runner] Finished successfully")
        {:ok, output}

      {^port, {:exit_status, code}} ->
        output = format_output(partial, lines, on_progress)
        Logger.error("[Python.Runner] Failed with exit code #{code}")
        {:error, %{exit_code: code, output: output}}
    after
      timeout ->
        output = format_output(partial, lines, on_progress)
        Logger.error("[Python.Runner] Timed out after #{timeout}ms")
        {:error, %{exit_code: :timeout, output: output}}
    end
  end

  defp format_output(partial, lines, on_progress) do
    lines = if partial == "", do: lines, else: keep_line(partial, lines, on_progress)
    lines |> Enum.reverse() |> Enum.join("\n")
  end

  defp keep_line(line, lines, on_progress) do
    case maybe_emit_progress(line, on_progress) do
      :progress ->
        lines

      :malformed_progress ->
        Logger.warning("[Python] discarded malformed ZAQ_PROGRESS line")
        lines

      :not_progress ->
        log_line(line)
        [line | lines]
    end
  end

  defp normalize_on_progress(fun) when is_function(fun, 1), do: fun
  defp normalize_on_progress(_), do: fn _payload -> :ok end

  # Decodes and forwards a `ZAQ_PROGRESS {json}` line. A line carrying the
  # sentinel but failing to decode to a map is reported as `:malformed_progress`
  # so the caller can drop it without logging its raw contents (it may carry
  # secrets) — see `collect_output/4`.
  defp maybe_emit_progress(@progress_sentinel <> json, on_progress) do
    case Jason.decode(json) do
      {:ok, payload} when is_map(payload) ->
        on_progress.(payload)
        :progress

      _ ->
        :malformed_progress
    end
  end

  defp maybe_emit_progress(_line, _on_progress), do: :not_progress

  defp log_line("✗" <> _ = line), do: Logger.error("[Python] #{line}")
  defp log_line("⚠" <> _ = line), do: Logger.warning("[Python] #{line}")
  defp log_line(line), do: Logger.info("[Python] #{line}")
end
