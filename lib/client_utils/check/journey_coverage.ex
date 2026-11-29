# Compiled only where the project has credo (an optional dependency).
if Code.ensure_loaded?(Credo.Check) do
  defmodule ClientUtils.Check.JourneyCoverage do
    @moduledoc """
    Credo check that holds `test/journeys/*_test.exs` to `.code_my_spec/journeys/*.yml`:
    one file per journey (`@moduletag journey: "<slug>"`), one test per stage
    (`@tag stage: "<id>"`), in the YAML's order.
    """

    use Credo.Check,
      id: "CMS0004",
      base_priority: :high,
      category: :warning,
      run_on_all: true,
      param_defaults: [
        journeys: ".code_my_spec/journeys/*.yml",
        stories: ".code_my_spec/stories/*.yml"
      ],
      explanations: [
        check: """
        A journey is covered when its walk tests every stage, in order.

        Each `.code_my_spec/journeys/<slug>.yml` has one test file under
        `test/journeys/` that says which journey it walks:

            @moduletag journey: "<slug>"

        and one test per stage, tagged with the stage's `id:` and in the YAML's
        order, since a stage starts where the one before it ended:

            @tag stage: "signs-in"
            test "the newcomer registers and lands signed in", ctx do

        A journey with no test file is planned, and is left alone, unless it is
        enforced: a landing merge named it in a `Journey-Enforced:` trailer
        (`ClientUtils.EnforcedJourneys`). Flagged: an enforced journey with no
        test file, a stage with no test before the
        last one under test (the ones after it are not built yet), a tag naming
        no stage of the journey, a stage out of order, a journey file that
        names no journey, and a stage's `stories:` id that no
        `.code_my_spec/stories/*.yml` has. A stage no walk can test is removed from the YAML.
        """,
        params: [
          journeys: "The glob of the journey files.",
          stories: "The glob of the story files; none found, no story is checked."
        ]
      ]

    @doc false
    @impl true
    def run_on_all_source_files(exec, source_files, params) do
      {:ok, _} = Application.ensure_all_started(:yaml_elixir)
      glob = Params.get(params, :journeys, __MODULE__)
      journeys = Map.new(Path.wildcard(glob), &read_journey/1)
      walks = Enum.filter(source_files, &walk?/1)

      walk_issues = Enum.flat_map(walks, &walk_issues(&1, journeys, glob, params))

      stories = Params.get(params, :stories, __MODULE__)
      unknown = unknown_stories(journeys, Path.wildcard(stories), params)

      # Only a run over the tests can say a journey has none.
      missing =
        if Enum.any?(source_files, &(&1.filename =~ ~r{(^|/)test/})),
          do: untested(journeys, walks, params),
          else: []

      append_issues_and_timings(walk_issues ++ missing ++ unknown, exec)
      :ok
    end

    defp read_journey(path) do
      {:ok, yaml} = YamlElixir.read_from_file(path)
      stages = yaml["stages"] || []
      ids = for stage <- stages, do: stage["id"]
      stories = for stage <- stages, story <- stage["stories"] || [], do: {stage["id"], story}
      {Path.basename(path, ".yml"), %{path: path, ids: ids, stories: stories}}
    end

    defp walk?(%SourceFile{filename: f}), do: f =~ ~r{(^|/)test/journeys/[^/]+_test\.exs$}

    defp walk_issues(source_file, journeys, glob, params) do
      meta = IssueMeta.for(source_file, params)
      {slug, line, tags} = tags_of(source_file)

      case journeys[slug] do
        nil ->
          [issue(meta, "names no journey in #{glob} (`@moduletag journey:`)", line || 1)]

        %{ids: ids} ->
          tested = Enum.map(tags, &elem(&1, 0))

          # A journey is built a stage at a time, so the stages after the last
          # one under test are not flagged here: the coverage step after the run
          # fails any stage without a passed test. A gap before it is flagged.
          last = Enum.max([0 | for({id, i} <- Enum.with_index(ids), id in tested, do: i)])

          stage_issues(meta, ids, tags) ++
            for {id, index} <- Enum.with_index(ids),
                index <= last,
                id not in tested,
                do: issue(meta, "stage #{id} of #{slug} has no test", line)
      end
    end

    defp stage_issues(meta, ids, tags) do
      {issues, _} =
        Enum.reduce(tags, {[], -1}, fn {id, line}, {issues, last} ->
          index = Enum.find_index(ids, &(&1 == id))

          cond do
            is_nil(index) ->
              {[issue(meta, "no stage #{id} in this journey", line) | issues], last}

            index <= last ->
              {[issue(meta, "stage #{id} is out of order", line) | issues], last}

            true ->
              {issues, index}
          end
        end)

      Enum.reverse(issues)
    end

    # A planned journey has no walk yet. One that landed is enforced for good.
    defp untested(journeys, _walks, _params) when map_size(journeys) == 0, do: []

    defp untested(journeys, walks, params) do
      tested = MapSet.new(walks, &elem(tags_of(&1), 0))
      # Read where the journeys are: credo may be run from another directory.
      {_slug, %{path: any}} = Enum.at(journeys, 0)
      enforced = ClientUtils.EnforcedJourneys.slugs(Path.dirname(any))

      for {slug, %{path: path}} <- Enum.sort(journeys), slug in enforced, slug not in tested do
        source = path |> File.read!() |> SourceFile.parse(path)

        issue(
          IssueMeta.for(source, params),
          "enforced journey #{slug} has no test in test/journeys/",
          1
        )
      end
    end

    defp unknown_stories(_journeys, [], _params), do: []

    defp unknown_stories(journeys, story_files, params) do
      known = MapSet.new(story_files, &story_id/1)

      for {_slug, %{path: path, stories: refs}} <- Enum.sort(journeys),
          {stage, story} <- refs,
          story not in known do
        text = File.read!(path)
        line = Enum.find_index(String.split(text, "\n"), &(&1 =~ story)) || 0
        meta = IssueMeta.for(SourceFile.parse(text, path), params)
        issue(meta, "stage #{stage} names story #{story}, which no story file has", line + 1)
      end
    end

    defp story_id(path) do
      case Regex.run(~r/^id: *"?([^"\s]+)/m, File.read!(path)) do
        [_, id] -> id
        nil -> nil
      end
    end

    # {journey slug, its line, [{stage id, line}] in file order}
    defp tags_of(source_file) do
      {slug, line, tags} =
        Credo.Code.prewalk(source_file, &collect/2, {nil, nil, []})

      {slug, line, Enum.reverse(tags)}
    end

    defp collect({:@, meta, [{:moduletag, _, [[journey: slug]]}]} = ast, {_, _, tags}),
      do: {ast, {slug, meta[:line], tags}}

    defp collect({:@, meta, [{:tag, _, [[stage: id]]}]} = ast, {slug, line, tags}),
      do: {ast, {slug, line, [{id, meta[:line]} | tags]}}

    defp collect(ast, acc), do: {ast, acc}

    defp issue(meta, message, line),
      do: format_issue(meta, message: message, line_no: line, trigger: "@tag")
  end
end
