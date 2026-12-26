defmodule ClientUtils.Evidence.FormatterTest do
  @moduledoc """
  `ClientUtils.Evidence.Formatter` with no evidence writer around it: a `mix test` an agent gives leaves its own whole
  file, one a person gives leaves none.
  """
  use ExUnit.Case, async: true

  setup do
    root = Path.join(System.tmp_dir!(), "formatter_#{System.unique_integer([:positive])}")
    File.mkdir_p!(Path.join(root, "test"))
    on_exit(fn -> File.rm_rf!(root) end)

    File.write!(Path.join(root, ".gitignore"), "/.code_my_spec/evidence/\n_build/\n")

    File.write!(Path.join(root, "mix.exs"), """
    defmodule Throwaway.MixProject do
      use Mix.Project
      def project, do: [app: :throwaway, version: "0.1.0", deps: []]
    end
    """)

    File.write!(Path.join(root, "test/test_helper.exs"), "ExUnit.start()\n")

    File.write!(Path.join(root, "test/math_test.exs"), """
    defmodule MathTest do
      use ExUnit.Case
      test "adds", do: assert(1 + 1 == 2)
      test "adds wrong", do: assert(1 + 1 == 3)
    end
    """)

    for args <- [
          ["init", "-q", "-b", "main"],
          ["config", "user.name", "Tess Tester"],
          ["config", "user.email", "tess@example.com"],
          ["config", "commit.gpgsign", "false"],
          ["add", "-A"],
          ["commit", "-q", "-m", "first"]
        ],
        do: git!(root, args)

    %{repo: root}
  end

  defp git!(repo, args) do
    {out, 0} = System.cmd("git", args, cd: repo, stderr_to_stdout: true)
    String.trim(out)
  end

  defp mix_test(repo, more, context) do
    args = ["-r", Path.expand("lib/client_utils/evidence/formatter.ex"), "-S", "mix", "test"]
    formatters = ["--formatter", "ClientUtils.Evidence.Formatter"]
    env = [{"MIX_ENV", "test"}, {"EVIDENCE_CONTEXT", context}, {"EVIDENCE_EXUNIT_SARIF", nil}]

    {_, status} =
      System.cmd("elixir", args ++ more ++ formatters, cd: repo, env: env, stderr_to_stdout: true)

    runs =
      for file <-
            Path.wildcard(Path.join(repo, ".code_my_spec/evidence/*.sarif"), match_dot: true) do
        %{"version" => "2.1.0", "runs" => [run]} = file |> File.read!() |> Jason.decode!()
        assert Path.basename(file, ".sarif") == run["automationDetails"]["guid"]
        run
      end

    {status, runs}
  end

  test "an agent's run says its work, command, time, CPU and what passed", ctx do
    {status, [run]} = mix_test(ctx.repo, ["test/math_test.exs"], "agent/implement/pay")

    assert run["automationDetails"]["id"] == "agent/implement/pay"
    assert [call] = run["invocations"]
    assert ["test", "test/math_test.exs" | _] = call["arguments"]
    assert call["exitCode"] == status and status == 2
    assert call["properties"]["cpuSeconds"] > 0
    {:ok, started, 0} = DateTime.from_iso8601(call["startTimeUtc"])
    {:ok, ended, 0} = DateTime.from_iso8601(call["endTimeUtc"])
    assert DateTime.diff(ended, started, :millisecond) in 100..60_000

    assert run["results"] |> Enum.map(&{&1["ruleId"], &1["kind"]}) |> Enum.sort() ==
             [{"MathTest test adds", "pass"}, {"MathTest test adds wrong", "fail"}]

    assert [%{"revisionId" => head, "branch" => "main", "properties" => %{"tree" => tree}}] =
             run["versionControlProvenance"]

    assert head == git!(ctx.repo, ["rev-parse", "HEAD"])
    assert tree == git!(ctx.repo, ["rev-parse", "HEAD^{tree}"])
  end

  test "a module that fails after its tests passed names each of them as failing", ctx do
    File.write!(Path.join(ctx.repo, "test/math_test.exs"), """
    defmodule MathTest do
      use ExUnit.Case

      setup_all do
        on_exit(fn -> raise "left a setting changed" end)
      end

      test "adds", do: assert(1 + 1 == 2)
    end
    """)

    {2, [run]} = mix_test(ctx.repo, [], "agent/fix/pay")

    assert [%{"ruleId" => "MathTest test adds", "kind" => "fail", "message" => %{"text" => text}}] =
             run["results"]

    assert text =~ "left a setting changed"
  end

  test "its CPU is the system's count of the run, what the kernel did for it too", ctx do
    File.write!(Path.join(ctx.repo, "test/math_test.exs"), """
    defmodule MathTest do
      use ExUnit.Case

      test "works itself and has the kernel work" do
        Enum.reduce(1..40_000_000, 0, &+/2)
        for _ <- 1..20_000, do: File.stat!("mix.exs")
        {out, 0} = System.cmd("ps", ["-o", "time=", "-p", System.pid()])
        File.write!("cpu", out)
      end
    end
    """)

    {0, [run]} = mix_test(ctx.repo, [], "agent/fix/pay")
    [call] = run["invocations"]

    said =
      for part <-
            ctx.repo |> Path.join("cpu") |> File.read!() |> String.trim() |> String.split(":"),
          reduce: 0.0 do
        sum -> sum * 60 + elem(Float.parse(part), 0)
      end

    # Looked at a moment apart; Linux's ps counts whole seconds.
    assert_in_delta call["properties"]["cpuSeconds"], said, 1.1
  end

  test "uncommitted work is said to be no tree of git's, and a person's run leaves nothing",
       ctx do
    assert {2, []} = mix_test(ctx.repo, [], nil)
    File.write!(Path.join(ctx.repo, "new.txt"), "x")
    {2, [run]} = mix_test(ctx.repo, [], "agent/fix/pay")
    assert [%{"properties" => %{"tree" => tree}}] = run["versionControlProvenance"]
    assert tree == String.duplicate("0", 40)
  end
end
