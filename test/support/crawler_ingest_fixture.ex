defmodule Zaq.CrawlerIngestFixture do
  @moduledoc false

  alias Zaq.Ingestion.Python.Runner

  def install(commands) when is_map(commands) do
    directory = Path.join(System.tmp_dir!(), "zaq-ingest-#{System.unique_integer([:positive])}")
    File.mkdir!(directory)
    executable = Path.join(directory, "crawler-ingest")

    clauses =
      Enum.map_join(commands, "\n", fn {command, body} ->
        "  #{command})\n#{body}\n    ;;"
      end)

    File.write!(executable, """
    #!/bin/sh
    set -e
    option() {
      name=$1
      shift
      while [ "$#" -gt 0 ]; do
        if [ "$1" = "$name" ]; then
          printf '%s' "${2-}"
          return 0
        fi
        shift
      done
      return 1
    }
    command=${1-}
    if [ "$#" -gt 0 ]; then shift; fi
    case "$command" in
    #{clauses}
      *) echo "Unknown crawler-ingest command: $command" >&2; exit 2 ;;
    esac
    """)

    File.chmod!(executable, 0o755)
    override(executable)
    ExUnit.Callbacks.on_exit(fn -> File.rm_rf!(directory) end)
    executable
  end

  def override(executable) do
    previous = Application.get_env(:zaq, Runner)
    Application.put_env(:zaq, Runner, executable: executable)

    ExUnit.Callbacks.on_exit(fn ->
      if previous,
        do: Application.put_env(:zaq, Runner, previous),
        else: Application.delete_env(:zaq, Runner)
    end)
  end
end
