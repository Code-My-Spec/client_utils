defmodule ClientUtils.Check.WalkReachTest do
  use ExUnit.Case, async: true

  alias ClientUtils.Check.WalkReach

  setup_all do
    {:ok, _} = Application.ensure_all_started(:credo)
    :ok
  end

  defp issues(source, filename),
    do: source |> Credo.SourceFile.parse(filename) |> WalkReach.run([])

  test "each forbidden mention is caught, and a step's own call is not" do
    for planted <- [
          ~s|Application.put_env(:my_app, :x, 1)|,
          ~s|Application.get_env(:my_app, :x)|,
          ~s|apply(MyApp.Repo, :all, [User])|,
          ~s|Code.eval_file("priv/repo/seeds.exs")|,
          ~s|registers(conn, "sam@example.com")|
        ] do
      assert [{^planted, 1}] = WalkReach.lines(planted)
    end

    assert WalkReach.lines(~s|JourneyWorld.mailed_link!("a@b.c", "/users/log-in/")|) == []
  end

  test "a spec may call its steps and nothing behind them" do
    clean = "defmodule S do\n  def go(conn), do: JourneySteps.Onboarding.opens_the_app(conn)\nend"
    assert issues(clean, "test/specs/onboarding_test.exs") == []

    reaching = "defmodule S do\n  def go(conn), do: MyApp.Repo.all(conn)\nend"
    assert [%{trigger: "MyApp.Repo.all"}] = issues(reaching, "test/specs/onboarding_test.exs")
    assert issues(reaching, "test/my_app/other_test.exs") == []
  end

  test "a shared step is held to the mentions only" do
    step = "defmodule JourneySteps.A do\n  def go(s), do: PhoenixTest.unwrap(s, & &1)\nend"
    assert [%{trigger: "unwrap("}] = issues(step, "test/support/journeys/journey_steps/a.ex")

    calls_app = "defmodule JourneySteps.A do\n  def go(s), do: Other.thing(s)\nend"
    assert issues(calls_app, "test/support/journeys/journey_steps/a.ex") == []
  end
end
