# ExUnit formatter for the evidence writer: a SARIF result for every test run.
#
#   elixir deps/client_utils/priv/evidence.exs run exunit -- \
#     mix test --formatter ClientUtils.Evidence.Formatter --formatter ExUnit.CLIFormatter
#
# The CLI formatter beside it keeps the console output. When the suite finishes
# this writes a SARIF 2.1.0 file to $EVIDENCE_EXUNIT_SARIF (the writer sets it,
# and folds these results into the one file it writes). One result per test that ran:
#
#   kind "pass", level "none"   a passing test
#   kind "fail", level "error"  a failing test, or one its module's setup_all
#                               failed, with the failure as its message and the
#                               test's file and line as its location
#
# ruleId is the test's module and name, "MathTest test adds numbers". Skipped
# and excluded tests did not run and are not results.
#
# With no writer around it, a run under $EVIDENCE_CONTEXT (the line sets it for an agent: agent/<step>/<work>) leaves
# the whole file itself, .code_my_spec/evidence/<guid>.sarif: its command, start, end and the BEAM's seconds of CPU
# beside the results. So every `mix test` an agent gives is measured, in the background too, once the app says
#
#   config :ex_unit, formatters: [ExUnit.CLIFormatter, ClientUtils.Evidence.Formatter]
#
# A run that is killed leaves none. Run by a person, with no context, nothing is written.
#
# It uses nothing but Elixir and OTP (JSON through OTP's :json or the small
# encoder below), so `elixir -r` can also load it in a project without client_utils.

defmodule ClientUtils.Evidence.Formatter do
  @moduledoc false
  use GenServer

  @impl true
  def init(_opts), do: {:ok, []}

  @impl true
  def handle_cast({:test_finished, test}, tests), do: {:noreply, [test | tests]}

  # A module that fails after its tests passed (an on_exit of setup_all) fails each of them: ExUnit counts them so.
  def handle_cast({:module_finished, %{state: {:failed, _}} = module}, tests) do
    {:noreply,
     for(
       test <- tests,
       do:
         if(test.module == module.name and test.state == nil,
           do: %{test | state: {:invalid, module}},
           else: test
         )
     )}
  end

  def handle_cast({:suite_finished, _times}, tests) do
    results = tests |> Enum.reverse() |> Enum.flat_map(&result/1)

    case {:init.get_status(), env("EVIDENCE_EXUNIT_SARIF"), env("EVIDENCE_CONTEXT")} do
      # Told to stop, the suite can still say it finished, short: no results is what says it did not.
      {{:stopping, _}, _, _} -> :ok
      {_, nil, nil} -> :ok
      {_, nil, context} -> whole(context, results)
      {_, path, _} -> write!(path, results)
    end

    {:noreply, tests}
  end

  def handle_cast(_event, tests), do: {:noreply, tests}

  defp env(name) do
    case System.get_env(name) do
      "" -> nil
      value -> value
    end
  end

  defp whole(context, results) do
    {wall, _} = :erlang.statistics(:wall_clock)
    now = DateTime.utc_now()
    failed = Enum.any?(results, &(&1["kind"] == "fail"))
    guid = uuid()

    write!(Path.join(".code_my_spec/evidence", guid <> ".sarif"), results, %{
      "automationDetails" => %{"id" => context, "guid" => guid, "correlationGuid" => guid},
      "versionControlProvenance" => [
        %{
          "revisionId" => git(["rev-parse", "HEAD"]),
          "branch" => git(["branch", "--show-current"]),
          "properties" => %{"tree" => tree()}
        }
      ],
      "invocations" => [
        %{
          "commandLine" => Enum.join(["mix" | System.argv()], " "),
          "arguments" => System.argv(),
          "startTimeUtc" => now |> DateTime.add(-wall, :millisecond) |> DateTime.to_iso8601(),
          "endTimeUtc" => DateTime.to_iso8601(now),
          "exitCode" => if(failed, do: 2, else: 0),
          "executionSuccessful" => not failed,
          "properties" => %{"cpuSeconds" => cpu()}
        }
      ]
    })
  end

  # Asked of the system: the BEAM's own count leaves out what the kernel did for it, a seventh to near half of a test run.
  defp cpu do
    case File.read("/proc/self/stat") do
      {:ok, stat} ->
        # After the name, which may hold spaces: utime and stime are the 12th and 13th, in hundredths.
        fields = stat |> String.split(") ") |> List.last() |> String.split()
        (String.to_integer(Enum.at(fields, 11)) + String.to_integer(Enum.at(fields, 12))) / 100

      _ ->
        {time, 0} = System.cmd("ps", ["-o", "time=", "-p", System.pid()])

        # [hours:]minutes:seconds.hundredths
        for part <- String.split(String.trim(time), ":"), reduce: 0.0 do
          sum -> sum * 60 + elem(Float.parse(part), 0)
        end
    end
  end

  # What was tested is a tree of git's only when nothing is uncommitted; all zeros says it is none.
  defp tree do
    if git(["status", "--porcelain"]) == "",
      do: git(["rev-parse", "HEAD^{tree}"]),
      else: String.duplicate("0", 40)
  end

  defp git(args) do
    {out, _} = System.cmd("git", args, stderr_to_stdout: true)
    String.trim(out)
  end

  defp uuid do
    <<a::32, b::16, _::4, c::12, _::2, d::14, e::48>> = :crypto.strong_rand_bytes(16)
    hex = Base.encode16(<<a::32, b::16, 4::4, c::12, 2::2, d::14, e::48>>, case: :lower)
    <<a::binary-8, b::binary-4, c::binary-4, d::binary-4, e::binary-12>> = hex
    Enum.join([a, b, c, d, e], "-")
  end

  defp write!(path, results, more \\ %{}) do
    run = %{
      "tool" => %{"driver" => %{"name" => "exunit", "version" => System.version()}},
      "results" => results
    }

    sarif = %{
      "$schema" => "https://json.schemastore.org/sarif-2.1.0.json",
      "version" => "2.1.0",
      "runs" => [Map.merge(run, more)]
    }

    File.mkdir_p!(Path.dirname(path))
    File.write!(path, encode(sarif))
  end

  defp result(%{state: nil} = test),
    do: [%{"kind" => "pass", "level" => "none", "ruleId" => rule(test)}]

  defp result(%{state: {:failed, failures}} = test),
    do: [fail(test, ExUnit.Formatter.format_test_failure(test, failures, 1, :infinity, &plain/2))]

  defp result(%{state: {:invalid, module}} = test) do
    failures =
      case module do
        %{state: {:failed, failures}} -> failures
        _ -> []
      end

    [
      fail(
        test,
        ExUnit.Formatter.format_test_all_failure(module, failures, 1, :infinity, &plain/2)
      )
    ]
  end

  # Skipped, excluded: never ran.
  defp result(_test), do: []

  defp fail(test, text) do
    %{
      "kind" => "fail",
      "level" => "error",
      "ruleId" => rule(test),
      "message" => %{"text" => String.slice(String.trim(text), 0, 4000)},
      "locations" => [
        %{
          "physicalLocation" => %{
            "artifactLocation" => %{"uri" => Path.relative_to(test.tags.file, File.cwd!())},
            "region" => %{"startLine" => test.tags.line}
          }
        }
      ]
    }
  end

  defp rule(test), do: "#{inspect(test.module)} #{test.name}"

  defp plain(:diff_enabled?, _), do: false
  defp plain(_key, text), do: text

  defp encode(term) do
    if Code.ensure_loaded?(:json) and function_exported?(:json, :encode, 1),
      do: IO.iodata_to_binary(:json.encode(term)),
      else: IO.iodata_to_binary(enc(term))
  end

  defp enc(n) when is_integer(n), do: Integer.to_string(n)
  defp enc(n) when is_float(n), do: Float.to_string(n)
  defp enc(n) when is_boolean(n), do: Atom.to_string(n)
  defp enc(s) when is_binary(s), do: [?", esc(s), ?"]
  defp enc(l) when is_list(l), do: [?[, Enum.map_intersperse(l, ?,, &enc/1), ?]]

  defp enc(m) when is_map(m),
    do: [?{, Enum.map_intersperse(m, ?,, fn {k, v} -> [enc(k), ?:, enc(v)] end), ?}]

  defp esc(s) do
    for <<c::utf8 <- s>>, into: "" do
      case c do
        ?" -> "\\\""
        ?\\ -> "\\\\"
        ?\n -> "\\n"
        ?\r -> "\\r"
        ?\t -> "\\t"
        c when c < 0x20 -> "\\u" <> String.pad_leading(Integer.to_string(c, 16), 4, "0")
        c -> <<c::utf8>>
      end
    end
  end
end
