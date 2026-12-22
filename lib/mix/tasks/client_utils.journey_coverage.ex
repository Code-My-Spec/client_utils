defmodule Mix.Tasks.ClientUtils.JourneyCoverage do
  @moduledoc """
  Every journey stage passed in the last journeys run.

      mix client_utils.journey_coverage [<project dir>]

  Reads the project's `.code_my_spec/journeys/*.yml` and the newest CTRF report
  in its `.code_my_spec/evidence/` that holds a journey test, and prints SARIF on
  stdout: one error per stage that has no passed test tagged `journey:<slug>`
  and `stage:<id>` (skipped is not passed; a journey no test names is planned and
  left alone, and so is a stage no test names, which is specified before it is
  built, unless the journey is enforced, see `ClientUtils.EnforcedJourneys`), one
  per enforced journey whose file is gone, and one when the report was made
  at another tree than the working tree's. Also one per enforced criterion
  (`ClientUtils.EnforcedJourneys.criteria/1`) with no passed test tagged
  `criterion:<scenario id>` in any report made at the working tree. Exits 1 when
  there is any, and fails when no report holds a journey test. Needs `yaml_elixir`.
  """
  @shortdoc "Fails unless every journey stage passed in the last journeys run"

  use Mix.Task

  alias ClientUtils.Evidence.CTRFFormatter

  @impl true
  def run(argv) do
    {:ok, _} = Application.ensure_all_started(:yaml_elixir)
    results = File.cd!(List.first(argv) || ".", &results/0)

    IO.puts(
      JSON.encode!(%{
        "version" => "2.1.0",
        "$schema" => "https://json.schemastore.org/sarif-2.1.0.json",
        "runs" => [
          %{"tool" => %{"driver" => %{"name" => "journey-coverage"}}, "results" => results}
        ]
      })
    )

    if results != [], do: exit({:shutdown, 1})
  end

  defp results do
    ctrf =
      reports()
      |> Enum.filter(&walk?/1)
      |> Enum.max_by(&File.stat!(&1).mtime, fn ->
        Mix.raise("no CTRF report holds a journey test")
      end)

    passed =
      for t <- tests(ctrf),
          t["status"] == "passed",
          into: MapSet.new(),
          do: MapSet.new(t["tags"] || [])

    # A journey no test in the report names is recorded but not built yet: its
    # file is written before its walk, so it is not held to one here.
    walked = for t <- tests(ctrf), tag <- t["tags"] || [], into: MapSet.new(), do: tag

    # So is a stage: specified before it is built, it lands on main with no
    # test yet (seen live, 2026-12-06: a specified stage turned main red for
    # three runs). So a stage no test names is left alone here, and the
    # enforcer fails it once it is latched.
    named = for t <- tests(ctrf), do: MapSet.new(t["tags"] || [])

    enforced = ClientUtils.EnforcedJourneys.slugs()

    gone =
      for slug <- Enum.sort(enforced), not File.exists?(".code_my_spec/journeys/#{slug}.yml") do
        %{
          "ruleId" => "enforced-journey-gone",
          "level" => "error",
          "message" => %{
            "text" => "enforced journey #{slug} has no .code_my_spec/journeys/#{slug}.yml"
          }
        }
      end

    stale(ctrf) ++
      gone ++
      unproven() ++
      for path <- Enum.sort(Path.wildcard(".code_my_spec/journeys/*.yml")),
          slug = Path.basename(path, ".yml"),
          "journey:#{slug}" in walked or slug in enforced,
          {:ok, yaml} = YamlElixir.read_from_file(path),
          stage <- yaml["stages"] || [],
          tags = MapSet.new(["journey:#{slug}", "stage:#{stage["id"]}"]),
          slug in enforced or Enum.any?(named, &MapSet.subset?(tags, &1)),
          not Enum.any?(passed, &MapSet.subset?(tags, &1)) do
        %{
          "ruleId" => "stage-not-passed",
          "level" => "error",
          "message" => %{
            "text" => "stage #{stage["id"]} of #{slug} has no passed test in #{ctrf}"
          },
          "locations" => [%{"physicalLocation" => %{"artifactLocation" => %{"uri" => path}}}]
        }
      end
  end

  # The suite and its --failed re-run each leave a report, so a criterion passed
  # in any report made at this tree is passed.
  defp unproven do
    tree = CTRFFormatter.tested_tree()

    passed =
      for path <- reports(),
          results = JSON.decode!(File.read!(path))["results"],
          results["environment"]["extra"]["codemyspec.tree"] in [nil, tree],
          %{"status" => "passed"} = t <- results["tests"],
          "criterion:" <> id <- t["tags"] || [],
          into: MapSet.new(),
          do: id

    for id <- Enum.sort(ClientUtils.EnforcedJourneys.criteria()), id not in passed do
      %{
        "ruleId" => "criterion-not-passed",
        "level" => "error",
        "message" => %{
          "text" =>
            "enforced criterion #{id} has no passed test tagged `@tag criterion: \"#{id}\"`"
        }
      }
    end
  end

  # A report with no tree (no commit yet) cannot be stale.
  defp stale(ctrf) do
    made = JSON.decode!(File.read!(ctrf))["results"]["environment"]["extra"]["codemyspec.tree"]
    now = made && CTRFFormatter.tested_tree()

    if made && now != made do
      [
        %{
          "ruleId" => "report-stale",
          "level" => "error",
          "message" => %{"text" => "#{ctrf} was made at tree #{made}, not this one (#{now})"},
          "locations" => [%{"physicalLocation" => %{"artifactLocation" => %{"uri" => ctrf}}}]
        }
      ]
    else
      []
    end
  end

  # A run stopped while it wrote leaves an empty file, which reports nothing.
  defp reports,
    do:
      ".code_my_spec/evidence/*.ctrf.json"
      |> Path.wildcard()
      |> Enum.reject(&(File.stat!(&1).size == 0))

  defp tests(path), do: JSON.decode!(File.read!(path))["results"]["tests"]

  defp walk?(path),
    do: Enum.any?(tests(path), &Enum.any?(&1["tags"] || [], fn t -> t =~ ~r/^journey:/ end))
end
