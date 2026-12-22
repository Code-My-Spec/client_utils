defmodule ClientUtils.Evidence.JourneyEvidenceTest do
  @moduledoc """
  The journey evidence, end to end: Credo's CMS0004 flags a journey with no
  walk; a walk run with the evidence formatters writes a CTRF report tagged by
  journey and stage; and `mix client_utils.journey_coverage` fails on a stage
  that did not pass, or when there is no report at all.

  The walk is a throwaway Mix project with no deps (Mix prunes any code path
  it was not given), so it loads the formatters' source with `elixir -r`.
  """
  use ExUnit.Case, async: true

  @walk """
  defmodule WalkTest do
    use ExUnit.Case
    @moduletag journey: "walk"

    @tag stage: "starts"
    test "starts", do: assert(true)

    @tag stage: "ends"
    test "ends", do: assert(1 + 1 == 2)
  end
  """

  setup do
    dir = Path.join(System.tmp_dir!(), "journey_evidence_#{System.unique_integer([:positive])}")
    on_exit(fn -> File.rm_rf!(dir) end)

    write!(dir, "mix.exs", """
    defmodule Throwaway.MixProject do
      use Mix.Project
      def project, do: [app: :throwaway, version: "0.1.0", deps: []]
    end
    """)

    write!(dir, "test/test_helper.exs", "ExUnit.start(exclude: [:journey])\n")
    write!(dir, "test/journeys/walk_test.exs", @walk)
    write!(dir, ".code_my_spec/journeys/walk.yml", "stages:\n  - id: starts\n  - id: ends\n")
    write!(dir, ".code_my_spec/journeys/ghost.yml", "stages:\n  - id: haunts\n")
    {_, 0} = System.cmd("git", ["init", "-q"], cd: dir)
    %{dir: dir}
  end

  test "a stage with no test is not flagged, after the built ones or ahead of them", %{dir: dir} do
    texts = fn ->
      {sarif, _} = credo(dir)

      for r <- JSON.decode!(sarif)["runs"] |> hd() |> Map.fetch!("results"),
          do: r["message"]["text"]
    end

    yml = ".code_my_spec/journeys/walk.yml"
    write!(dir, yml, "stages:\n  - id: starts\n  - id: ends\n  - id: not-built-yet\n")
    assert texts.() == []

    write!(dir, yml, "stages:\n  - id: skipped\n  - id: starts\n  - id: ends\n")
    # A stage added ahead of built ones is specified, not built: the latch holds it.
    assert texts.() == []
  end

  test "a journey with no walk yet is left alone, a walk writes CTRF, and coverage fails the run without it",
       %{dir: dir} do
    {sarif, _} = credo(dir)
    assert JSON.decode!(sarif)["runs"] |> hd() |> Map.fetch!("results") == []

    assert {_, 0} = walk(dir)
    assert [ctrf] = Path.wildcard(Path.join(dir, ".code_my_spec/evidence/*.ctrf.json"))
    tags = for t <- JSON.decode!(File.read!(ctrf))["results"]["tests"], do: Enum.sort(t["tags"])
    assert Enum.sort(tags) == [~w(journey:walk stage:ends), ~w(journey:walk stage:starts)]

    # ghost.yml has no walk: recorded, not built, so coverage passes with it there.
    # An empty report, as a run stopped while it wrote leaves, is no report.
    File.write!(Path.join(dir, ".code_my_spec/evidence/empty.ctrf.json"), "")
    assert {out, 0} = coverage(dir)
    assert results(out) == []

    write!(dir, "test/journeys/walk_test.exs", String.replace(@walk, "1 + 1 == 2", "1 + 1 == 3"))
    File.rm_rf!(Path.join(dir, ".code_my_spec/evidence"))
    assert {_, 2} = walk(dir)
    assert {out, 1} = coverage(dir)
    assert [%{"message" => %{"text" => "stage ends of walk" <> _}}] = results(out)

    File.rm_rf!(Path.join(dir, ".code_my_spec/evidence"))
    assert {out, status} = coverage(dir)
    assert status != 0
    assert out =~ "no CTRF report holds a journey test"
  end

  # Seen live, 2026-12-06: a specify work landed a fifth stage on a journey
  # whose walk covered four, and main's ci was red until someone took it out.
  test "a stage specified after the walk was built, which no test names yet, is left alone",
       %{dir: dir} do
    journey = Path.join(dir, ".code_my_spec/journeys/walk.yml")
    File.write!(journey, File.read!(journey) <> "  - id: comes-later\n")

    assert {_, 0} = walk(dir)
    assert {out, 0} = coverage(dir)
    assert results(out) == []

    # A stage a test names is still held to a passed one.
    write!(dir, "test/journeys/walk_test.exs", String.replace(@walk, "1 + 1 == 2", "1 + 1 == 3"))
    File.rm_rf!(Path.join(dir, ".code_my_spec/evidence"))
    assert {_, 2} = walk(dir)
    assert {out, 1} = coverage(dir)
    assert [%{"message" => %{"text" => "stage ends of walk" <> _}}] = results(out)
  end

  test "a journey on the server's signed list is enforced: no walk is flagged, and neither it nor its file can go",
       %{dir: dir} do
    write!(dir, ".code_my_spec/journeys/ENFORCED", signed(["ghost"]))

    {sarif, _} = credo(dir)

    assert [%{"message" => %{"text" => "enforced journey ghost has no test in test/journeys/"}}] =
             JSON.decode!(sarif)["runs"] |> hd() |> Map.fetch!("results")

    assert {_, 0} = walk(dir)
    assert {out, 1} = coverage(dir)
    assert Enum.any?(results(out), &(&1["message"]["text"] =~ "stage haunts of ghost"))

    File.rm!(Path.join(dir, ".code_my_spec/journeys/ghost.yml"))
    assert {out, 1} = coverage(dir)
    assert Enum.any?(results(out), &(&1["ruleId"] == "enforced-journey-gone"))
  end

  test "a line the server did not sign stops the checks: one slug under another's signature",
       %{dir: dir} do
    [_ghost, signature] = String.split(signed(["ghost"]))
    write!(dir, ".code_my_spec/journeys/ENFORCED", signed(["ghost"]) <> "walk #{signature}\n")

    assert {_, 0} = walk(dir)
    assert {out, status} = coverage(dir)
    assert status != 0
    assert out =~ "has a line no CodeMySpec server signed"
  end

  test "a stage's story that no story file has is flagged", %{dir: dir} do
    File.rm!(Path.join(dir, ".code_my_spec/journeys/ghost.yml"))
    write!(dir, ".code_my_spec/stories/1-start.yml", "id: kept1234\ntitle: Starts\n")

    write!(dir, ".code_my_spec/journeys/walk.yml", """
    stages:
      - id: starts
        stories: [kept1234]
      - id: ends
        stories: [gone5678]
    """)

    {sarif, _} = credo(dir)

    assert [%{"message" => %{"text" => text}}] =
             JSON.decode!(sarif)["runs"] |> hd() |> Map.fetch!("results")

    assert text == "stage ends names story gone5678, which no story file has"
  end

  test "a report made at another tree is stale", %{dir: dir} do
    File.rm!(Path.join(dir, ".code_my_spec/journeys/ghost.yml"))
    write!(dir, ".gitignore", "/_build/\n/deps/\n/.code_my_spec/evidence/\n")
    git = ~w(-c user.name=t -c user.email=t@t.invalid)
    {_, 0} = System.cmd("git", git ++ ~w(add -A), cd: dir)
    {_, 0} = System.cmd("git", git ++ ~w(commit -qm walk), cd: dir)

    assert {_, 0} = walk(dir)
    [ctrf] = Path.wildcard(Path.join(dir, ".code_my_spec/evidence/*.ctrf.json"))
    assert JSON.decode!(File.read!(ctrf))["results"]["environment"]["extra"]["codemyspec.tree"]
    # The run's own evidence is not part of the tree it was made at.
    assert {out, 0} = coverage(dir)
    assert results(out) == []

    write!(dir, "lib/changed.ex", "")
    assert {out, 1} = coverage(dir)
    assert [%{"ruleId" => "report-stale"}] = results(out)
  end

  test "an enforced criterion needs a passed test tagged with it; an unsigned line fails the run",
       %{dir: dir} do
    list = ".code_my_spec/stories/ENFORCED"

    tagged =
      String.replace(
        @walk,
        ~s(@tag stage: "starts"),
        ~s(@tag stage: "starts"\n  @tag criterion: "made1234")
      )

    write!(dir, "test/journeys/walk_test.exs", tagged)
    assert {_, 0} = walk(dir)

    write!(dir, list, signed(["made1234"], "criterion"))
    assert {out, 0} = coverage(dir)
    assert results(out) == []

    write!(dir, list, signed(["made1234", "none5678"], "criterion"))
    assert {out, 1} = coverage(dir)
    assert [%{"ruleId" => "criterion-not-passed", "message" => %{"text" => text}}] = results(out)
    assert text =~ "none5678"

    # A journey's signature is not a criterion's.
    write!(dir, list, signed(["made1234"]))
    assert {out, status} = coverage(dir)
    assert status != 0
    assert out =~ "no CodeMySpec server signed"
  end

  # A list as the server writes it, each line signed with the key the tests trust.
  defp signed(slugs, kind \\ "journey") do
    {_public, private} = :crypto.generate_key(:eddsa, :ed25519, :binary.copy(<<7>>, 32))

    Enum.map_join(Enum.sort(slugs), fn slug ->
      message = ClientUtils.EnforcedJourneys.message(slug, kind)
      "#{slug} #{Base.encode64(:crypto.sign(:eddsa, :none, message, [private, :ed25519]))}\n"
    end)
  end

  defp write!(dir, path, body) do
    path = Path.join(dir, path)
    File.mkdir_p!(Path.dirname(path))
    File.write!(path, body)
  end

  defp credo(dir) do
    config = Path.join(dir, "credo.exs")

    File.write!(
      config,
      inspect(%{
        configs: [
          %{
            name: "default",
            files: %{included: [Path.join(dir, "test/")]},
            checks: %{
              enabled: [
                {ClientUtils.Check.JourneyCoverage,
                 [
                   journeys: Path.join(dir, ".code_my_spec/journeys/*.yml"),
                   stories: Path.join(dir, ".code_my_spec/stories/*.yml")
                 ]}
              ]
            }
          }
        ]
      })
    )

    System.cmd("mix", ["credo", "--config-file", config, "--strict", "--format", "sarif"],
      env: [{"MIX_ENV", "test"}]
    )
  end

  defp walk(dir) do
    clean =
      for v <-
            ~w(MIX_EXS MIX_BUILD_PATH MIX_BUILD_ROOT MIX_DEPS_PATH MIX_LOCKFILE MIX_TEST_PARTITION),
          do: {v, nil}

    System.cmd("elixir", ClientUtils.EvidenceCase.exunit() ++ ~w(--seed 0 --include journey),
      cd: dir,
      env: [{"MIX_ENV", "test"} | clean],
      stderr_to_stdout: true
    )
  end

  defp coverage(dir) do
    System.cmd("mix", ["client_utils.journey_coverage", dir],
      env: [{"MIX_ENV", "test"}],
      stderr_to_stdout: true
    )
  end

  defp results(out), do: hd(JSON.decode!(out)["runs"])["results"]
end
