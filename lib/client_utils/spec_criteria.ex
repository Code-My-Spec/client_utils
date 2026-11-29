defmodule ClientUtils.SpecCriteria do
  @moduledoc """
  Holds a project's specs (`test/specs/**/*_test.exs`) to its story files, from
  one test module in the project:

      defmodule MyApp.SpecCriteriaTest do
        use ClientUtils.SpecCriteria, givens: SpecCase
      end

  - Every `@tag criterion: "<id>"` is the id of a scenario in
    `.code_my_spec/stories/*.yml`, on a test that runs (not skipped, not
    excluded), and on one test only.
  - Every public arity-1 function of the `givens` module (a `setup` step) has a
    spec tagged `@tag given: :<name>`: the spec that shows the given lands
    where a person would have.

  It reads the tags ExUnit holds, so no spelling hides one.
  """

  defmacro __using__(opts) do
    quote do
      use ExUnit.Case, async: true

      setup_all do
        Enum.each(Path.wildcard("test/specs/**/*.exs"), &Code.require_file/1)
        %{tests: ClientUtils.SpecCriteria.tests()}
      end

      test "every given is proven by a spec tagged with it", %{tests: tests} do
        givens = ClientUtils.SpecCriteria.givens(unquote(opts[:givens]))
        assert givens != []
        assert [] == givens -- for(%{tags: %{given: given}} <- tests, do: given)
      end

      test "every criterion tag is a story scenario's id, on one test that runs",
           %{tests: tests} do
        tagged = Enum.filter(tests, &Map.has_key?(&1.tags, :criterion))
        assert tagged != []
        assert [] == ClientUtils.SpecCriteria.unproven(tagged)
        assert %{} == ClientUtils.SpecCriteria.repeated(tagged)
      end
    end
  end

  @doc false
  def tests do
    for {module, _} <- :code.all_loaded(),
        function_exported?(module, :__ex_unit__, 0),
        test <- module.__ex_unit__().tests,
        do: test
  end

  @doc false
  def givens(module) do
    for {name, 1} <- module.__info__(:functions),
        not String.starts_with?(Atom.to_string(name), "__"),
        do: name
  end

  @doc "The tagged tests whose criterion no story has, or that will not run."
  def unproven(tagged, stories \\ ".code_my_spec/stories/*.yml") do
    scenarios =
      for file <- Path.wildcard(stories),
          rule <- YamlElixir.read_from_file!(file)["rules"] || [],
          scenario <- rule["scenarios"] || [],
          into: MapSet.new(),
          do: scenario["id"]

    excluded = ExUnit.configuration()[:exclude]

    for %{tags: tags} = test <- tagged,
        (tags.criterion not in scenarios or tags[:skip]) || Enum.any?(excluded, &tags[&1]),
        do: {Path.relative_to_cwd(tags.file), test.name, tags.criterion}
  end

  @doc "The criteria more than one test carries."
  def repeated(tagged),
    do: tagged |> Enum.frequencies_by(& &1.tags.criterion) |> Map.filter(&(elem(&1, 1) > 1))
end
