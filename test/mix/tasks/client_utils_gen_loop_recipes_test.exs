defmodule Mix.Tasks.ClientUtils.Gen.LoopRecipesTest do
  use ExUnit.Case, async: false

  import ExUnit.CaptureIO

  @moduletag :tmp_dir

  @ci_just Path.expand("priv/ci.just")

  defp install(dir, justfile) do
    File.write!(Path.join(dir, "justfile"), justfile)
    capture_io(fn -> File.cd!(dir, fn -> Mix.Tasks.ClientUtils.Gen.LoopRecipes.run([]) end) end)
  end

  # `mix` and `npm` stubs that log each call, MIX_ENV included, to calls.log.
  defp just(dir, args) do
    bin = Path.join(dir, "bin")
    File.mkdir_p!(bin)

    for tool <- ~w(mix npm) do
      path = Path.join(bin, tool)
      File.write!(path, ~s(#!/bin/sh\necho "${MIX_ENV:--} #{tool} $*" >> "#{dir}/calls.log"\n))
      File.chmod!(path, 0o755)
    end

    {_, 0} =
      System.cmd("just", args,
        cd: dir,
        env: [{"PATH", bin <> ":" <> System.get_env("PATH")}],
        stderr_to_stdout: true
      )

    dir |> Path.join("calls.log") |> File.read!() |> String.split("\n", trim: true)
  end

  test "installs loop.just, and a justfile that imports it can replace one recipe", %{
    tmp_dir: dir
  } do
    install(dir, """
    set allow-duplicate-recipes
    import 'loop.just'

    copy-teardown:
        @echo mine
    """)

    assert {"mine\n", 0} = System.cmd("just", ["copy-teardown"], cd: dir)
    assert {out, 0} = System.cmd("just", ["-n", "copy-setup"], cd: dir, stderr_to_stdout: true)
    assert out =~ "mix deps.get"
  end

  test "a project without assets runs no npm and no assets build", %{tmp_dir: dir} do
    install(dir, "set allow-duplicate-recipes\nimport 'loop.just'\n")
    File.write!(Path.join(dir, "mix.exs"), "aliases: [setup: [\"deps.get\"]]")

    assert just(dir, ["copy-setup"]) == ["- mix deps.get"]
    File.rm!(Path.join(dir, "calls.log"))

    calls = just(dir, ["certify", "out"])
    refute Enum.any?(calls, &(&1 =~ ~r/npm|assets/))
    assert List.last(calls) =~ "test mix client_utils.sarif out/spex.sarif -- mix spex"
  end

  test "a project with journey tests has them walked by run and certify, after the suite", %{
    tmp_dir: dir
  } do
    install(dir, "set allow-duplicate-recipes\nimport 'loop.just'\n")
    File.write!(Path.join(dir, "mix.exs"), "aliases: []")
    File.mkdir_p!(Path.join(dir, "test/journeys"))
    File.write!(Path.join(dir, "test/journeys/first_test.exs"), "")

    for recipe <- ~w(certify run) do
      File.rm_rf!(Path.join(dir, "calls.log"))
      calls = just(dir, [recipe, "out"])
      suite = Enum.find_index(calls, &(&1 =~ "out/exunit.sarif -- mix test"))
      walks = Enum.find_index(calls, &(&1 =~ "out/journeys.sarif -- mix test --seed 0 --include journey"))
      assert suite && walks && suite < walks, recipe
    end
  end

  test "a project with assets installs its packages once and builds before the spex", %{
    tmp_dir: dir
  } do
    install(dir, "set allow-duplicate-recipes\nimport 'loop.just'\n")
    File.mkdir_p!(Path.join(dir, "assets"))
    File.write!(Path.join(dir, "assets/package.json"), "{}")
    File.write!(Path.join(dir, "assets/package-lock.json"), "{}")
    File.write!(Path.join(dir, "mix.exs"), ~s(aliases: ["assets.build": ["esbuild app"]]))

    assert just(dir, ["copy-setup"]) == ["- mix deps.get", "- npm ci --prefix assets"]

    for recipe <- ~w(certify run) do
      File.rm!(Path.join(dir, "calls.log"))
      calls = just(dir, [recipe, "out"])
      build = Enum.find_index(calls, &(&1 == "test mix assets.build"))
      spex = Enum.find_index(calls, &(&1 =~ "-- mix spex"))
      assert build && build + 1 == spex, recipe

      if recipe == "certify" do
        assert Enum.find_index(calls, &(&1 =~ "--warnings-as-errors")) < build
      end
    end
  end

  test "imported before ci.just, loop.just's certify is the loop's and ci keeps static", %{
    tmp_dir: dir
  } do
    out =
      install(dir, """
      set allow-duplicate-recipes
      import 'loop.just'
      import '#{@ci_just}'
      """)

    refute out =~ "move import"
    calls = just(dir, ["certify", "out"])
    assert Enum.any?(calls, &(&1 =~ "-- mix spex"))

    {ci, 0} = System.cmd("just", ["--show", "ci"], cd: dir)
    assert ci =~ "just static"
  end

  test "warns when ci.just is imported before loop.just", %{tmp_dir: dir} do
    out =
      install(dir, """
      set allow-duplicate-recipes
      import? '#{@ci_just}'
      import 'loop.just'
      """)

    assert out =~ "move import 'loop.just' above the ci.just import"
  end
end
