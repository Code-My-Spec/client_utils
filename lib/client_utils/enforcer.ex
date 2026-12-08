defmodule ClientUtils.Enforcer do
  @moduledoc """
  Holds what is latched to its test.

  - A story scenario with `enforce: true` and `latch: true` must have a test
    tagged `criterion: "<its id>"`.
  - A journey stage with `latch: true` must have a test tagged
    `journey: "<slug>"` and `stage: "<its id>"`.

  A skipped test does not count. `latch/2` sets the latches: the loop does it
  when the story's or journey's build starts, so one may land on main
  specified, unlatched, before its tests exist. A stage marked
  `enforce: false` is written down only and is never latched.

  It reads the YAML files and the tags ExUnit holds for each test; it runs no test.
  """

  @stories ".code_my_spec/stories"
  @journeys ".code_my_spec/journeys"
  @tests "test/**/*_test.exs"
  @true_values [true, "true"]

  @doc """
  What is latched and no test in `tests` carries, or only a skipped one does:
  `{file, text}`. `tests` are ExUnit's own (`load/1`).
  """
  @spec missing([%{tags: map()}], String.t(), String.t()) :: [{String.t(), String.t()}]
  def missing(tests, stories \\ @stories, journeys \\ @journeys) do
    tags = for %{tags: tags} <- tests, !tags[:skip], do: tags
    criteria = for %{criterion: id} <- tags, into: MapSet.new(), do: id
    stages = for %{journey: slug, stage: id} <- tags, into: MapSet.new(), do: {slug, id}

    scenarios =
      for file <- Path.wildcard(Path.join(stories, "*.yml")),
          rule <- List.wrap(YamlElixir.read_from_file!(file)["rules"]),
          scenario <- List.wrap(rule["scenarios"]),
          scenario["enforce"] in @true_values and scenario["latch"] in @true_values,
          id = to_string(scenario["id"]),
          id not in criteria,
          do: {file, "latched scenario #{id} has no test that runs tagged criterion: \"#{id}\""}

    scenarios ++
      for file <- Path.wildcard(Path.join(journeys, "*.yml")),
          journey = YamlElixir.read_from_file!(file),
          slug = to_string(journey["slug"] || Path.basename(file, ".yml")),
          %{} = stage <- List.wrap(journey["stages"]),
          stage["latch"] in @true_values,
          id = to_string(stage["id"]),
          {slug, id} not in stages,
          do:
            {file,
             "latched stage #{id} has no test that runs tagged journey: \"#{slug}\" and stage: \"#{id}\""}
  end

  @doc "What `missing/2` found, as SARIF 2.1.0: one error per scenario, at its story file."
  @spec sarif([{String.t(), String.t()}]) :: map()
  def sarif(missing) do
    rule = "latched-untested"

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
                    "text" => "A latched scenario or stage has a test that runs"
                  }
                }
              ]
            }
          },
          "results" =>
            for {file, text} <- missing do
              %{
                "ruleId" => rule,
                "level" => "error",
                "message" => %{"text" => text},
                "locations" => [
                  %{
                    "physicalLocation" => %{
                      "artifactLocation" => %{"uri" => Path.relative_to_cwd(file)}
                    }
                  }
                ]
              }
            end
        }
      ]
    }
  end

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
  Sets `latch: true` in the file at `path` and answers how many it latched:
  for `:story`, on every enforced scenario not latched yet, right under its
  `enforce`; for `:journey`, on every stage not latched yet and not marked
  `enforce: false`, right under its `- id`. The rest of the file is untouched.
  """
  @spec latch(:story | :journey, String.t()) :: {:ok, non_neg_integer()} | {:error, String.t()}
  def latch(kind, path) do
    case File.read(path) do
      {:ok, text} ->
        lines = String.split(text, "\n")
        latched = if kind == :story, do: latch_lines(lines), else: latch_stages(lines)
        File.write!(path, Enum.join(latched, "\n"))
        {:ok, length(latched) - length(lines)}

      {:error, reason} ->
        {:error, "#{path}: #{:file.format_error(reason)}"}
    end
  end

  # A stage opens at `- id:` and runs to the next one; its keys sit two past the dash.
  defp latch_stages(lines) do
    lines
    |> Enum.chunk_while([], &chunk_stage/2, &{:cont, Enum.reverse(&1), []})
    |> Enum.flat_map(fn [first | rest] = stage ->
      with [_, indent] <- Regex.run(~r/^(\s*)- id:/, first),
           false <- Enum.any?(stage, &(&1 =~ ~r/^\s*(latch:|enforce:\s*"?false)/)) do
        [first, indent <> "  latch: true" | rest]
      else
        _ -> stage
      end
    end)
  end

  defp chunk_stage(line, []), do: {:cont, [line]}

  defp chunk_stage(line, acc) do
    if line =~ ~r/^\s*- id:/, do: {:cont, Enum.reverse(acc), [line]}, else: {:cont, [line | acc]}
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
