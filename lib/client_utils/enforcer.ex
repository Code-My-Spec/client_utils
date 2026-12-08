defmodule ClientUtils.Enforcer do
  @moduledoc """
  Holds a latched scenario to its test. A story scenario with `enforce: true`
  and `latch: true` must have a test tagged `@tag criterion: "<its id>"`, not
  skipped. `latch/1` sets `latch: true` on a story's enforced scenarios: the
  loop does it when the story's build starts, so a story may land on main
  specified, unlatched, before its tests exist.

  It reads files only: the story YAML and the text of the test files.
  """

  @stories ".code_my_spec/stories"
  @tests "test/**/*.exs"
  @true_values [true, "true"]

  @doc "The latched, enforced scenarios with no tagged test that runs: `{story file, scenario id}`."
  @spec missing(String.t(), String.t()) :: [{String.t(), String.t()}]
  def missing(stories \\ @stories, tests \\ @tests) do
    tagged = tagged(tests)

    for file <- Path.wildcard(Path.join(stories, "*.yml")),
        rule <- List.wrap(YamlElixir.read_from_file!(file)["rules"]),
        scenario <- List.wrap(rule["scenarios"]),
        scenario["enforce"] in @true_values and scenario["latch"] in @true_values,
        id = to_string(scenario["id"]),
        id not in tagged,
        do: {file, id}
  end

  # The criterion ids test files tag, leaving out a test tagged to be skipped.
  # A test's tags are the `@tag` lines above it; comments and blank lines may
  # sit between, any other line ends them.
  defp tagged(tests) do
    for file <- Path.wildcard(tests),
        id <- file |> File.read!() |> file_ids(),
        into: MapSet.new(),
        do: id
  end

  defp file_ids(text) do
    {ids, _tags} =
      text
      |> String.split("\n")
      |> Enum.reduce({[], []}, fn line, {ids, tags} ->
        cond do
          line =~ ~r/^\s*@tag\b/ -> {ids, [line | tags]}
          line =~ ~r/^\s*(#.*)?$/ -> {ids, tags}
          line =~ ~r/^\s*(test|spec|scenario)[ (]/ -> {ids ++ tag_ids(tags), []}
          true -> {ids, []}
        end
      end)

    ids
  end

  defp tag_ids(tags) do
    if Enum.any?(tags, &(&1 =~ ~r/@tag\s+(:skip|skip:)/)),
      do: [],
      else:
        for(
          tag <- tags,
          [id] <- Regex.scan(~r/criterion: "([^"]+)"/, tag, capture: :all_but_first),
          do: id
        )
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
