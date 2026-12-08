defmodule ClientUtils.Enforcer do
  @moduledoc """
  Holds a latched scenario to its test. A story scenario with `enforce: true`
  and `latch: true` must have a test tagged `criterion: "<its id>"`, not
  skipped. `latch/1` sets `latch: true` on a story's enforced scenarios: the
  loop does it when the story's build starts, so a story may land on main
  specified, unlatched, before its tests exist.

  It reads the story YAML and the tags ExUnit holds for each test; it runs no test.
  """

  @stories ".code_my_spec/stories"
  @tests "test/**/*_test.exs"
  @true_values [true, "true"]

  @doc """
  The latched, enforced scenarios no test in `tests` carries, or only a skipped
  one does: `{story file, scenario id}`. `tests` are ExUnit's own (`load/1`).
  """
  @spec missing(String.t(), [%{tags: map()}]) :: [{String.t(), String.t()}]
  def missing(stories \\ @stories, tests) do
    tagged =
      for %{tags: %{criterion: id} = tags} <- tests, !tags[:skip], into: MapSet.new(), do: id

    for file <- Path.wildcard(Path.join(stories, "*.yml")),
        rule <- List.wrap(YamlElixir.read_from_file!(file)["rules"]),
        scenario <- List.wrap(rule["scenarios"]),
        scenario["enforce"] in @true_values and scenario["latch"] in @true_values,
        id = to_string(scenario["id"]),
        id not in tagged,
        do: {file, id}
  end

  @doc "What `missing/2` found, as SARIF 2.1.0: one error per scenario, at its story file."
  @spec sarif([{String.t(), String.t()}]) :: map()
  def sarif(missing) do
    rule = "latched-scenario-untested"

    %{
      "version" => "2.1.0",
      "$schema" => "https://json.schemastore.org/sarif-2.1.0.json",
      "runs" => [
        %{
          "tool" => %{
            "driver" => %{
              "name" => "enforcer",
              "rules" => [
                %{
                  "id" => rule,
                  "shortDescription" => %{
                    "text" => "A latched, enforced scenario has a test that runs"
                  }
                }
              ]
            }
          },
          "results" =>
            for {file, id} <- missing do
              %{
                "ruleId" => rule,
                "level" => "error",
                "message" => %{"text" => message(id)},
                "locations" => [
                  %{
                    "physicalLocation" => %{
                      "artifactLocation" => %{"uri" => Path.relative_to_cwd(file)}
                    }
                  }
                ],
                "partialFingerprints" => %{"scenario" => id}
              }
            end
        }
      ]
    }
  end

  @doc false
  def message(id), do: "latched scenario #{id} has no test that runs tagged criterion: \"#{id}\""

  @doc """
  Every test the files matching `glob` define, as ExUnit holds them, so a tag
  from `@moduletag`, a `describe` or a macro counts and a commented one does
  not. It compiles the files and runs nothing: no test helper, no database.
  """
  @spec load(String.t()) :: [ExUnit.Test.t()]
  def load(glob \\ @tests) do
    Application.load(:ex_unit)
    Application.put_env(:ex_unit, :autorun, false)
    {:ok, _} = Application.ensure_all_started(:ex_unit)

    {:ok, modules, _} =
      Kernel.ParallelCompiler.require(Path.wildcard(glob), return_diagnostics: true)

    for module <- modules,
        function_exported?(module, :__ex_unit__, 0),
        test <- module.__ex_unit__().tests,
        do: test
  end

  @doc """
  Sets `latch: true` on every enforced scenario of the story file at `path`
  that is not latched yet, and answers how many it latched. The line goes in
  right under the scenario's `enforce`, so the rest of the file is untouched.
  """
  @spec latch(String.t()) :: {:ok, non_neg_integer()} | {:error, String.t()}
  def latch(path) do
    case File.read(path) do
      {:ok, text} ->
        latched = for(l <- String.split(text, "\n"), l =~ ~r/^\s*latch:\s*"?true"?\s*$/, do: l)
        lines = text |> String.split("\n") |> latch_lines()
        File.write!(path, Enum.join(lines, "\n"))
        after_count = Enum.count(lines, &(&1 =~ ~r/^\s*latch:\s*"?true"?\s*$/))
        {:ok, after_count - length(latched)}

      {:error, reason} ->
        {:error, "#{path}: #{:file.format_error(reason)}"}
    end
  end

  # A scenario's keys sit at one indent; `- ` opens it. `enforce: true` gets a
  # `latch: true` beside it unless its scenario already carries a latch.
  defp latch_lines(lines) do
    lines
    |> Enum.with_index()
    |> Enum.flat_map(fn {line, at} ->
      case Regex.run(~r/^(\s*)(- )?enforce:\s*"?true"?\s*$/, line) do
        [_, indent | dash] ->
          pad = indent <> String.duplicate(" ", if(dash == ["- "], do: 2, else: 0))

          if latched?(lines, at, String.length(pad)),
            do: [line],
            else: [line, pad <> "latch: true"]

        nil ->
          [line]
      end
    end)
  end

  # Whether the scenario around line `at`, whose keys sit at `indent`, has a latch line.
  defp latched?(lines, at, indent) do
    key? = fn line -> line =~ ~r/^\s{#{indent}}\S/ and not (line =~ ~r/^\s{#{indent}}- /) end
    opens? = fn line -> line =~ ~r/^\s{#{indent - 2}}- / end

    before =
      lines |> Enum.take(at) |> Enum.reverse() |> Enum.take_while(&(key?.(&1) or opens?.(&1)))

    before =
      Enum.take(
        before,
        Enum.find_index(before, opens?) |> then(&((&1 || length(before) - 1) + 1))
      )

    rest = lines |> Enum.drop(at + 1) |> Enum.take_while(key?)

    Enum.any?(before ++ rest, &(&1 =~ ~r/^\s*(- )?latch:/))
  end
end
