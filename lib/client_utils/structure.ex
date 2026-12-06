defmodule ClientUtils.Structure do
  @moduledoc """
  A project's architecture as its structure file says it
  (`.code_my_spec/architecture/structure.json`), and whether the code's real
  references keep to it.

  The file is the same for every stack. It names the project's modules, each
  by the files (`paths`, globs) or names (`namespaces`) that belong to it,
  with what it `may_depend_on`, what it `exports`, and whether the modules
  may form a cycle. Names are joined by `.` or by `::`, as the stack writes them:

      {
        "existing_violations": "baseline",
        "acyclic": true,
        "modules": [
          {"name": "billing", "namespaces": ["App.Billing"], "paths": ["lib/app/billing/**"],
           "exports": ["App.Billing"], "may_depend_on": ["accounts"]},
          {"name": "invoicing", "parent": "billing", "namespaces": ["App.Billing.Invoicing"]}
        ],
        "externals": {"forbidden_in": {"billing": ["Phoenix.LiveView"]}},
        "baseline": [{"from": "accounts", "to": "billing", "file": "lib/app/accounts/plan.ex"}]
      }

  `existing_violations` is `block` unless it says `baseline`. The file is JSON
  so that every stack reads it with what it already has.

  A module with a `parent` is nested in it. A module may use what its children
  export; it may use a sibling or its parent only if it names it; and what a
  module or any of its ancestors names, it may use. A name in a nested module
  is used rightly from outside when the module, or an ancestor that exports
  the name, may be depended on.

  `check/2` takes that and the references a stack's own tooling found, each a
  map with `from_file`, `from_name`, `to_name` and, when known, `to_file`,
  `line` and `external` (the package a name outside the project belongs to).
  It knows nothing of any language: how the references are found is the
  stack's business (`ClientUtils.Structure.ElixirReferences` for Elixir).
  """

  @type ref :: %{
          required(:from_file) => String.t(),
          required(:from_name) => String.t(),
          required(:to_name) => String.t(),
          optional(:to_file) => String.t() | nil,
          optional(:line) => pos_integer() | nil,
          optional(:external) => String.t() | nil
        }

  @type violation :: %{
          rule: String.t(),
          message: String.t(),
          file: String.t() | nil,
          line: pos_integer() | nil,
          from: String.t() | nil,
          to: String.t() | nil
        }

  @rules %{
    "not-allowed" => "A module depends on a module its structure entry does not allow.",
    "not-exported" => "A module uses a name another module does not export.",
    "cycle" => "Modules depend on each other in a cycle.",
    "forbidden-external" => "A module uses an outside package its structure entry forbids.",
    "unclassified" => "A source file belongs to no module in the structure file.",
    "stale-baseline" => "A baseline entry no longer matches any violation.",
    "invalid-structure" => "The structure file names something that does not exist.",
    "outside-plan" => "A work changed a module its plan does not touch.",
    "invalid-plan" => "A plan touches something that is no module of the structure file."
  }

  @doc "The rules a violation can be of, each with what it means."
  @spec rules() :: %{String.t() => String.t()}
  def rules, do: @rules

  @doc "Reads a structure file. `{:error, reason}` when it is missing or is not a map."
  @spec read(String.t()) :: {:ok, map()} | {:error, String.t()}
  def read(path) do
    with {:ok, text} <- File.read(path),
         {:ok, %{} = structure} <- Jason.decode(text) do
      {:ok, structure}
    else
      {:ok, _other} -> {:error, "#{path} is not a structure file: it has no `modules`"}
      {:error, reason} -> {:error, "#{path} cannot be read: #{inspect(reason)}"}
    end
  end

  @doc """
  The module of the structure a file and name belong to, or nil. A name under
  a module's `namespaces` belongs to it, the longest such namespace winning;
  else the first module one of whose `paths` matches the file.
  """
  @spec module_of(map(), String.t() | nil, String.t() | nil) :: String.t() | nil
  def module_of(structure, file, name) do
    modules = List.wrap(structure["modules"])

    by_name =
      for %{"name" => module} = entry <- modules,
          namespace <- List.wrap(entry["namespaces"]),
          is_binary(name) and under?(name, namespace),
          do: {String.length(namespace), module}

    case Enum.max(by_name, fn -> nil end) do
      {_length, module} ->
        module

      nil ->
        Enum.find_value(modules, fn entry ->
          (is_binary(file) and Enum.any?(List.wrap(entry["paths"]), &glob?(&1, file))) &&
            entry["name"]
        end)
    end
  end

  @doc """
  The violations of `structure` among `references`, sorted by file and line.
  Violations a `baseline` entry accepts are left out when the file says
  `existing_violations: baseline`; an entry that accepts nothing is itself a
  violation, so a baseline only shrinks.
  """
  @spec check(map(), [ref()]) :: [violation()]
  def check(structure, references) do
    modules = Map.new(List.wrap(structure["modules"]), &{&1["name"], &1})

    edges =
      for reference <- references do
        Map.merge(reference, %{
          from: module_of(structure, reference.from_file, reference.from_name),
          to: module_of(structure, reference[:to_file], reference.to_name)
        })
      end

    found =
      invalid(structure, modules) ++
        unclassified(edges) ++
        Enum.flat_map(edges, &edge(&1, modules, structure)) ++
        cycles(structure, edges)

    {kept, stale} = baseline(structure, found)

    (kept ++ stale)
    |> Enum.uniq()
    |> Enum.sort_by(&{&1.file || "", &1.line || 0, &1.rule, &1.message})
  end

  @doc """
  The violations of a work's `plan` among the files it `changed`: a changed
  file in a module the plan's `touches` does not name, sorted by file. A plan
  that touches a module touches the modules nested in it. A file's module is
  found by its path, and by the names `references` show it defines; a file in
  no module (a test, a document) is not the plan's business.
  """
  @spec plan_check(map(), map(), [String.t()], [ref()]) :: [violation()]
  def plan_check(structure, plan, changed, references) do
    modules = Map.new(List.wrap(structure["modules"]), &{&1["name"], &1})
    touches = List.wrap(plan["touches"])
    names = Enum.group_by(references, & &1.from_file, & &1.from_name)

    unknown =
      for name <- touches, not is_map_key(modules, name) do
        violation(
          "invalid-plan",
          "the plan touches #{name}, which is not a module of the structure file",
          nil,
          nil,
          nil,
          name
        )
      end

    outside =
      for file <- Enum.uniq(changed),
          module <- modules_of(structure, file, Map.get(names, file, [])),
          is_binary(module),
          not Enum.any?([module | ancestors(modules, module)], &(&1 in touches)) do
        may = if touches == [], do: "nothing", else: Enum.join(touches, ", ")

        violation(
          "outside-plan",
          "#{file} is in #{module}, which this work's plan does not touch; it touches #{may}",
          file,
          nil,
          module,
          nil
        )
      end

    Enum.sort_by(unknown ++ outside, &{&1.file || "", &1.message})
  end

  # A file's modules: those of the names it defines, else the one its path says.
  defp modules_of(structure, file, names) do
    case names |> Enum.map(&module_of(structure, file, &1)) |> Enum.uniq() do
      [] -> [module_of(structure, file, nil)]
      found -> found
    end
  end

  # Names the file gives that are no module: a typo there allows nothing, silently.
  defp invalid(structure, modules) do
    named =
      for {name, entry} <- modules, other <- List.wrap(entry["may_depend_on"]), do: {name, other}

    forbidden = Map.keys(get_in(structure, ["externals", "forbidden_in"]) || %{})

    orphans =
      for {name, %{"parent" => "" <> up}} <- modules, not is_map_key(modules, up) do
        violation(
          "invalid-structure",
          "#{name} has the parent #{up}, which is not a module of the structure file",
          nil,
          nil,
          name,
          up
        )
      end

    orphans ++
      for({name, other} <- named, not is_map_key(modules, other)) do
        violation(
          "invalid-structure",
          "#{name} may depend on #{other}, which is not a module of the structure file",
          nil,
          nil,
          name,
          other
        )
      end ++
      for name <- forbidden, not is_map_key(modules, name) do
        violation(
          "invalid-structure",
          "externals.forbidden_in names #{name}, which is not a module of the structure file",
          nil,
          nil,
          name,
          nil
        )
      end
  end

  defp unclassified(edges) do
    for %{from: nil, from_file: file} <- edges, uniq: true do
      violation(
        "unclassified",
        "#{file} belongs to no module of the structure file",
        file,
        nil,
        nil,
        nil
      )
    end
  end

  defp edge(%{from: nil}, _modules, _structure), do: []

  # A name outside the project: only what the file forbids counts.
  defp edge(%{to: nil, external: "" <> package} = e, _modules, structure) do
    forbidden = get_in(structure, ["externals", "forbidden_in", e.from]) || []

    if Enum.any?(forbidden, &(under?(e.to_name, &1) or &1 == package)),
      do: [
        violation(
          "forbidden-external",
          "#{e.from} uses #{e.to_name}, which it may not",
          e.from_file,
          e[:line],
          e.from,
          package
        )
      ],
      else: []
  end

  defp edge(%{to: nil}, _modules, _structure), do: []
  defp edge(%{from: same, to: same}, _modules, _structure), do: []

  # A name inside a nested module is also its ancestors' to give: the use
  # stands when the module or any ancestor (but the user itself) both may be
  # depended on and exports the name. Else the nearest one's refusal is told.
  defp edge(e, modules, _structure) do
    candidates = [e.to | ancestors(modules, e.to) -- [e.from]]

    refusals = Enum.map(candidates, &judge(e, &1, modules))
    if [] in refusals, do: [], else: hd(refusals)
  end

  defp judge(e, to, modules) do
    exports = modules[to]["exports"]

    cond do
      not allowed?(e.from, to, modules) ->
        allowed = List.wrap(modules[e.from]["may_depend_on"])

        may =
          case allowed do
            [] -> "nothing"
            few when length(few) <= 8 -> Enum.join(few, ", ")
            many -> "#{length(many)} modules, not this one"
          end

        [
          violation(
            "not-allowed",
            "#{e.from} uses #{e.to_name} of #{to}; #{e.from} may depend on #{may}",
            e.from_file,
            e[:line],
            e.from,
            to
          )
        ]

      is_list(exports) and not Enum.any?(exports, &export?(&1, e.to_name)) ->
        [
          violation(
            "not-exported",
            "#{e.from} uses #{e.to_name}, which #{to} does not export; it exports #{Enum.join(exports, ", ")}",
            e.from_file,
            e[:line],
            e.from,
            to
          )
        ]

      true ->
        []
    end
  end

  # A module may use its own children; a sibling or its parent only when it
  # names it; anything else when it or one of its ancestors names it.
  defp allowed?(from, to, modules) do
    own = List.wrap(modules[from]["may_depend_on"])

    cond do
      parent(modules, to) == from ->
        true

      parent(modules, to) == parent(modules, from) or parent(modules, from) == to ->
        to in own

      true ->
        Enum.any?(
          [from | ancestors(modules, from)],
          &(to in List.wrap(modules[&1]["may_depend_on"]))
        )
    end
  end

  defp parent(modules, name), do: modules[name]["parent"]

  defp ancestors(modules, name, seen \\ []) do
    case parent(modules, name) do
      nil -> []
      up -> if up in seen, do: [], else: [up | ancestors(modules, up, [up | seen])]
    end
  end

  # Each cycle among the modules the references really join, once.
  defp cycles(%{"acyclic" => true} = structure, edges) do
    modules = Map.new(List.wrap(structure["modules"]), &{&1["name"], &1})
    nested? = fn a, b -> a in ancestors(modules, b) or b in ancestors(modules, a) end

    graph =
      for(
        %{from: from, to: to} <- edges,
        is_binary(from) and is_binary(to) and from != to and not nested?.(from, to),
        uniq: true,
        do: {from, to}
      )
      |> Enum.group_by(&elem(&1, 0), &elem(&1, 1))

    graph
    |> Map.keys()
    |> Enum.flat_map(&cycles_from(&1, &1, graph, [&1]))
    |> Enum.map(&canonical/1)
    |> Enum.uniq()
    |> Enum.map(fn cycle ->
      path = Enum.join(cycle ++ [hd(cycle)], " -> ")

      violation(
        "cycle",
        "modules depend on each other in a cycle: #{path}",
        nil,
        nil,
        hd(cycle),
        nil
      )
    end)
  end

  defp cycles(_structure, _edges), do: []

  defp cycles_from(start, at, graph, path) do
    Enum.flat_map(graph[at] || [], fn
      ^start -> [Enum.reverse(path)]
      next -> if next in path, do: [], else: cycles_from(start, next, graph, [next | path])
    end)
  end

  # A cycle is the same cycle wherever it is entered: start it at its least name.
  defp canonical(cycle) do
    least = Enum.min(cycle)
    {before, from} = Enum.split_while(cycle, &(&1 != least))
    from ++ before
  end

  defp baseline(%{"existing_violations" => "baseline"} = structure, found) do
    entries = List.wrap(structure["baseline"])

    accepted? = fn v, entry ->
      v.rule in ["not-allowed", "not-exported"] and v.from == entry["from"] and
        v.to == entry["to"] and
        (is_nil(entry["file"]) or entry["file"] == v.file)
    end

    kept = Enum.reject(found, fn v -> Enum.any?(entries, &accepted?.(v, &1)) end)

    stale =
      for entry <- entries, not Enum.any?(found, &accepted?.(&1, entry)) do
        where = if entry["file"], do: " in #{entry["file"]}", else: ""

        violation(
          "stale-baseline",
          "the baseline accepts #{entry["from"]} -> #{entry["to"]}#{where}, which no longer happens: take the entry out",
          nil,
          nil,
          entry["from"],
          entry["to"]
        )
      end

    {kept, stale}
  end

  defp baseline(_structure, found), do: {found, []}

  defp violation(rule, message, file, line, from, to),
    do: %{rule: rule, message: message, file: file, line: line, from: from, to: to}

  # Names are joined by `.` (Elixir) or `::` (Rust).
  defp under?(name, namespace),
    do: name == namespace or String.starts_with?(name, [namespace <> ".", namespace <> "::"])

  # An export is a name, or a name ending `.*` or `::*` for it and everything under it.
  defp export?(export, name) do
    cond do
      String.ends_with?(export, "::*") -> under?(name, String.slice(export, 0..-4//1))
      String.ends_with?(export, ".*") -> under?(name, String.slice(export, 0..-3//1))
      true -> name == export
    end
  end

  # `**` any folders, `*` anything but a slash.
  defp glob?(glob, file) do
    pattern =
      glob
      |> Regex.escape()
      |> String.replace("\\*\\*/", "(?:.*/)?")
      |> String.replace("\\*\\*", ".*")
      |> String.replace("\\*", "[^/]*")

    Regex.match?(Regex.compile!("^" <> pattern <> "$"), file)
  end

  @doc "The violations as a SARIF 2.1.0 log, each an error of the tool `structure`."
  @spec sarif([violation()]) :: map()
  def sarif(violations) do
    %{
      "version" => "2.1.0",
      "$schema" => "https://json.schemastore.org/sarif-2.1.0.json",
      "runs" => [
        %{
          "tool" => %{
            "driver" => %{
              "name" => "structure",
              "rules" =>
                for(
                  {id, text} <- @rules,
                  do: %{"id" => id, "shortDescription" => %{"text" => text}}
                )
            }
          },
          "results" => Enum.map(violations, &result/1)
        }
      ]
    }
  end

  defp result(violation) do
    base = %{
      "ruleId" => violation.rule,
      "level" => "error",
      "message" => %{"text" => violation.message}
    }

    case violation.file do
      nil ->
        base

      file ->
        region = if violation.line, do: %{"region" => %{"startLine" => violation.line}}, else: %{}

        Map.put(base, "locations", [
          %{"physicalLocation" => Map.merge(%{"artifactLocation" => %{"uri" => file}}, region)}
        ])
    end
  end
end
