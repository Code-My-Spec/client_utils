defmodule Mix.Tasks.ClientUtils.Sarif do
  @moduledoc """
  Runs a command and writes its outcome as a SARIF 2.1.0 file, for a recipe to
  use when the tool it calls does not write SARIF itself.

      mix client_utils.sarif <output file> -- <command> [args...]

  The tool is named after the output file (its basename without `.sarif`). No
  results when the command exits 0. When a `mix test` run fails, one error
  result per failing test, with its name, failure text and file and line.
  Otherwise (another command, or a test run that died before any test failed)
  one error result with the last 4000 characters of its output. Exits with the
  command's status, and records the call in `meta.json` beside the output file.
  Prints one line with the verdict; for a failure, the end of the output first.
  """
  @shortdoc "Runs a command and records its outcome as SARIF"

  use Mix.Task

  @impl true
  def run([output, "--" | [command | args]]) do
    name = output |> Path.basename() |> String.replace_suffix(".sarif", "")

    started_at = DateTime.utc_now()
    started = System.monotonic_time(:millisecond)
    {out, status} = System.cmd(command, args, stderr_to_stdout: true)
    took_ms = System.monotonic_time(:millisecond) - started

    invocation = %{
      "arguments" => args,
      "exitCode" => status,
      "executionSuccessful" => status == 0,
      "startTimeUtc" => DateTime.to_iso8601(started_at),
      "endTimeUtc" => DateTime.to_iso8601(DateTime.utc_now())
    }

    File.mkdir_p!(Path.dirname(output))

    File.write!(
      output,
      Jason.encode!(sarif(name, invocation, results(command, args, out, status)))
    )

    merge_meta(Path.dirname(output), %{
      "analyzer_calls" => %{name => Enum.join([command | args], " ")},
      "analyzers" => %{
        name => %{
          "at" => DateTime.to_iso8601(DateTime.utc_now()),
          "took_ms" => took_ms,
          "exit" => status
        }
      }
    })

    # One verdict line per check, so whoever runs the recipe can tell green
    # from red; a red one shows the end of what the command printed.
    if status == 0 do
      IO.puts("#{name}: passed in #{div(took_ms, 1000)}s")
    else
      IO.puts(String.slice(out, -4000, 4000))
      IO.puts("#{name}: FAILED (exit #{status}) in #{div(took_ms, 1000)}s")
    end

    System.halt(status)
  end

  # Every writer merges its own part into the meta.json beside the SARIF files.
  defp merge_meta(dir, fields) do
    path = Path.join(dir, "meta.json")

    kept =
      with {:ok, json} <- File.read(path), {:ok, %{} = meta} <- Jason.decode(json) do
        meta
      else
        _none -> %{}
      end

    merged =
      kept
      |> Map.put_new("tree", Path.basename(dir))
      |> Map.merge(fields, fn _key, a, b ->
        if is_map(a) and is_map(b), do: Map.merge(a, b), else: b
      end)

    File.write!(path, Jason.encode!(merged))
  end

  defp sarif(name, invocation, results) do
    %{
      "version" => "2.1.0",
      "runs" => [
        %{
          "tool" => %{"driver" => %{"name" => name}},
          "invocations" => [invocation],
          "results" => results
        }
      ]
    }
  end

  defp results(_command, _args, _out, 0), do: []

  # Any command: `mix spex` and recipes that wrap `mix test` print failures the same way.
  defp results(_command, _args, out, _status) do
    case test_failures(out) do
      [] -> tail(out)
      failures -> failures
    end
  end

  defp tail(out),
    do: [%{"level" => "error", "message" => %{"text" => String.slice(out, -4000, 4000)}}]

  # ExUnit prints each failure as `  N) test name (Module)`, then `file:line`,
  # then the failure text, before the closing `Finished in` summary.
  defp test_failures(out) do
    out
    |> String.replace(~r/\e\[[0-9;]*m/, "")
    |> String.split(~r/\nFinished in /)
    |> hd()
    |> String.split(~r/^ +\d+\) /m)
    |> tl()
    |> Enum.flat_map(fn chunk ->
      case Regex.run(~r/\A([^\n]*)\n\s*([^\n]+):(\d+)\n(.*)\z/s, chunk) do
        [_, title, file, line, body] ->
          [
            %{
              "level" => "error",
              "message" => %{"text" => String.slice("#{title}\n#{String.trim(body)}", 0, 2000)},
              "locations" => [
                %{
                  "physicalLocation" => %{
                    "artifactLocation" => %{"uri" => file},
                    "region" => %{"startLine" => String.to_integer(line)}
                  }
                }
              ]
            }
          ]

        nil ->
          []
      end
    end)
  end
end
