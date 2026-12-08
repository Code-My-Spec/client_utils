defmodule ClientUtils.EnforcerTest do
  use ExUnit.Case, async: true

  alias ClientUtils.Enforcer

  @moduletag :tmp_dir

  @story """
  id: st0ry001
  title: A story
  rules:
    - rule: A rule.
      id: rule0001
      scenarios:
        - happy_path: The first.
          enforce: true
          id: aaaa1111
        - id: bbbb2222
          failure_path: The second.
          enforce: "true"
        - happy_path: Written down only.
          enforce: false
          id: cccc3333
  """

  defp project(dir, story, test) do
    stories = Path.join(dir, "stories")
    File.mkdir_p!(stories)
    File.mkdir_p!(Path.join(dir, "test"))
    File.write!(Path.join(stories, "a-story.yml"), story)
    File.write!(Path.join(dir, "test/a_test.exs"), test)
    {stories, Path.join(dir, "test/**/*.exs"), Path.join(stories, "a-story.yml")}
  end

  test "an enforced scenario not latched is left alone", %{tmp_dir: dir} do
    {stories, tests, _file} = project(dir, @story, "")
    assert Enforcer.missing(stories, tests) == []
  end

  test "latch marks only the enforced scenarios, once, and they then need tests", %{tmp_dir: dir} do
    {stories, tests, file} = project(dir, @story, "")

    assert {:ok, 2} = Enforcer.latch(file)
    assert {:ok, 0} = Enforcer.latch(file)

    scenarios =
      file
      |> YamlElixir.read_from_file!()
      |> Map.fetch!("rules")
      |> hd()
      |> Map.fetch!("scenarios")

    assert for(s <- scenarios, do: {s["id"], s["latch"]}) ==
             [{"aaaa1111", true}, {"bbbb2222", true}, {"cccc3333", nil}]

    assert Enforcer.missing(stories, tests) == [{file, "aaaa1111"}, {file, "bbbb2222"}]
  end

  test "a tagged test meets a latched scenario; a skipped one does not", %{tmp_dir: dir} do
    tests = """
    @tag criterion: "aaaa1111"
    # A comment between the tag and its test.
    test "the first" do
    end

    @tag :skip
    @tag criterion: "bbbb2222"
    test "the second" do
    end

    # @tag criterion: "bbbb2222"
    test "a commented tag is no tag" do
    end
    """

    {stories, glob, file} = project(dir, @story, tests)
    {:ok, 2} = Enforcer.latch(file)

    assert Enforcer.missing(stories, glob) == [{file, "bbbb2222"}]
  end
end
