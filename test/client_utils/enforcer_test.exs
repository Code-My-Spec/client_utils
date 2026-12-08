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

  defp project(dir, story) do
    stories = Path.join(dir, "stories")
    File.mkdir_p!(stories)
    File.write!(Path.join(stories, "a-story.yml"), story)
    {stories, Path.join(stories, "a-story.yml")}
  end

  test "an enforced scenario not latched is left alone", %{tmp_dir: dir} do
    {stories, _file} = project(dir, @story)
    assert Enforcer.missing(stories, []) == []
  end

  test "latch marks only the enforced scenarios, once, and they then need tests", %{tmp_dir: dir} do
    {stories, file} = project(dir, @story)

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

    assert Enforcer.missing(stories, []) == [{file, "aaaa1111"}, {file, "bbbb2222"}]
  end

  test "a tagged test meets a latched scenario; a skipped one does not", %{tmp_dir: dir} do
    {stories, file} = project(dir, @story)
    {:ok, 2} = Enforcer.latch(file)

    tests = [
      %{tags: %{criterion: "aaaa1111"}},
      %{tags: %{criterion: "bbbb2222", skip: true}},
      %{tags: %{}}
    ]

    assert Enforcer.missing(stories, tests) == [{file, "bbbb2222"}]

    assert %{
             "runs" => [
               %{"tool" => %{"driver" => %{"name" => "enforcer"}}, "results" => [result]}
             ]
           } =
             Enforcer.sarif([{file, "bbbb2222"}])

    assert %{"level" => "error", "ruleId" => "latched-scenario-untested"} = result
    assert result["message"]["text"] =~ "bbbb2222"
    assert %{"runs" => [%{"results" => []}]} = Enforcer.sarif([])
  end

  @tag criterion: "enforcer-reads-this-tag"
  test "load reads the tags ExUnit holds, running nothing" do
    # shortcut: loads this file's own compiled module instead of compiling a fixture, which would register a second suite module mid-run.
    assert Enum.any?(
             __MODULE__.__ex_unit__().tests,
             &(&1.tags[:criterion] == "enforcer-reads-this-tag")
           )
  end
end
