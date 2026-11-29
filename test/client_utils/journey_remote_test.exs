defmodule ClientUtils.JourneyRemoteTest do
  @moduledoc """
  journeys-run-remote: a browser journey goes where `CMS_JOURNEY_BASE_URL`
  says, and names what it creates per run.
  None of this reaches the network.
  """

  use ExUnit.Case, async: true

  alias ClientUtils.JourneyRemote

  @local "http://localhost:4002"

  describe "base_url/2" do
    test "is the given URL when CMS_JOURNEY_BASE_URL is set" do
      assert JourneyRemote.base_url("https://uat.codemyspec.com/", @local) ==
               "https://uat.codemyspec.com"

      assert JourneyRemote.remote?("https://uat.codemyspec.com")
    end

    test "is the local test endpoint when it is unset" do
      assert JourneyRemote.base_url(nil, @local) == @local
      assert JourneyRemote.base_url("", @local) == @local
      refute JourneyRemote.remote?(nil)
    end
  end

  test "unique/1 never repeats, so a second run does not collide with the first" do
    names = for _ <- 1..50, do: JourneyRemote.unique("journey-project")

    assert Enum.uniq(names) == names
    assert Enum.all?(names, &String.starts_with?(&1, "journey-project-"))
  end

  test "e2e tests are excluded unless this is a browser run" do
    assert JourneyRemote.exclusions(nil, nil) == [:e2e]
    assert JourneyRemote.exclusions("0", "") == [:e2e]
    assert JourneyRemote.exclusions("1", nil) == []
    assert JourneyRemote.exclusions("true", nil) == []
    assert JourneyRemote.exclusions(nil, "https://uat.example.test") == []
  end
end
