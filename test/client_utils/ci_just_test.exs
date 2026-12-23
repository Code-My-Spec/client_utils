defmodule ClientUtils.CiJustTest do
  @moduledoc """
  priv/ci.just: ci runs the journeys after the suite on the LiveView driver,
  never in a browser, under priv/time_limit.sh.
  """
  use ExUnit.Case, async: true

  @ci_just Path.expand("priv/ci.just")
  @time_limit Path.expand("priv/time_limit.sh")
  @journeys "--include journey test/journeys/*_test.exs"

  defp recipe(name) do
    {body, 0} = System.cmd("just", ["-f", @ci_just, "--show", name], stderr_to_stdout: true)
    String.split(body, "\n", trim: true)
  end

  defp index(lines, fragment), do: Enum.find_index(lines, &String.contains?(&1, fragment))

  test "ci runs static, the hook, the suite, then the journeys" do
    ci = recipe("ci")

    steps =
      Enum.map(
        ["just static", "just ci-extra", "run exunit -- {{ exunit }} ||", @journeys],
        &index(ci, &1)
      )

    assert Enum.all?(steps), inspect(steps)
    assert steps == Enum.sort(steps)
  end

  test "retry runs static and the hook first, and always ends with journey coverage" do
    retry = recipe("retry")
    static = index(retry, "just static")
    coverage = index(retry, "just journey-coverage")

    assert static < index(retry, "just ci-extra")
    assert index(retry, "just ci-extra") < index(retry, "run exunit")
    # No early exit between the start and coverage: a skipped step still reaches it.
    refute retry
           |> Enum.slice(0..coverage)
           |> Enum.any?(&(&1 =~ ~r/\bexit\b/ and not (&1 =~ "|| exit 1")))
  end

  test "ci and retry never run certify, the loop's name, which loop.just may own" do
    for name <- ~w(ci retry), do: refute(index(recipe(name), "just certify"), name)
    assert index(recipe("certify"), "just static")
  end

  test "certify runs the tests and the walks that are touched in one command, from what new-line wrote down" do
    assert ["MIX_ENV=test mix test --stale --exclude test"] =
             recipe("new-line") |> Enum.take(-1) |> Enum.map(&String.trim/1)

    assert [run] = Enum.filter(recipe("certify"), &(&1 =~ "--stale"))
    assert run =~ "--seed 0 --include journey"
  end

  @tag :tmp_dir
  test "static fails on two migrations at one version in a folder", %{tmp_dir: dir} do
    script = Path.expand("priv/migration_versions.sh")
    assert index(recipe("static"), "migration_versions")
    File.mkdir_p!(Path.join(dir, "priv/repo/migrations"))
    File.mkdir_p!(Path.join(dir, "priv/other/migrations"))
    File.touch!(Path.join(dir, "priv/repo/migrations/20260101000000_a.exs"))
    File.touch!(Path.join(dir, "priv/other/migrations/20260101000000_a.exs"))
    assert {_, 0} = System.cmd("sh", [script], cd: dir, stderr_to_stdout: true)

    File.touch!(Path.join(dir, "priv/repo/migrations/20260101000000_b.exs"))
    assert {out, 1} = System.cmd("sh", [script], cd: dir, stderr_to_stdout: true)
    assert out =~ "priv/repo/migrations has more than one migration at version: 20260101000000"
  end

  test "ci, retry and static never drive a browser" do
    for name <- ~w(ci retry static certify), line <- recipe(name) do
      refute line =~ ~r/CMS_E2E|CMS_JOURNEY_SLIDES_DIR|playwright|npm ci/, "#{name}: #{line}"
    end
  end

  test "the journey step runs under the time limit" do
    for name <- ~w(ci retry) do
      line = Enum.at(recipe(name), index(recipe(name), @journeys))
      assert line =~ ~s({{ time_limit }} 600 10 "journey step" -- {{ evidence }} run), name
    end
  end

  test "a step that ignores SIGTERM is killed and fails" do
    pids = Path.join(System.tmp_dir!(), "time_limit_#{System.unique_integer([:positive])}")
    on_exit(fn -> File.rm(pids) end)

    # A parent and a child, both ignoring SIGTERM, spinning.
    hang =
      "trap '' TERM; (trap '' TERM; echo $BASHPID >> #{pids}; while :; do :; done) & " <>
        "echo $$ >> #{pids}; while :; do :; done"

    started = System.monotonic_time(:millisecond)

    {out, status} =
      System.cmd(@time_limit, ["1", "1", "journey step", "--", "bash", "-c", hang],
        stderr_to_stdout: true
      )

    assert status == 124
    assert out =~ "ci: the journey step timed out after 1s and was killed"
    assert System.monotonic_time(:millisecond) - started < 10_000

    Process.sleep(300)

    for pid <- pids |> File.read!() |> String.split("\n", trim: true) do
      {_, alive} = System.cmd("kill", ["-0", pid], stderr_to_stdout: true)
      refute alive == 0, "process #{pid} outlived the limit"
    end
  end

  test "a step inside the limit keeps its own status" do
    assert {_, 3} = System.cmd(@time_limit, ["30", "1", "x", "--", "bash", "-c", "exit 3"])
    assert {"hi\n", 0} = System.cmd(@time_limit, ["30", "1", "x", "--", "echo", "hi"])
  end
end
