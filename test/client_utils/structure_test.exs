defmodule ClientUtils.StructureTest do
  use ExUnit.Case, async: true

  alias ClientUtils.Structure

  @cases :client_utils
         |> :code.priv_dir()
         |> Path.join("structure_cases/cases.json")
         |> File.read!()
         |> Jason.decode!()

  for %{"name" => name} = kase <- @cases do
    @kase kase
    test "shared case: #{name}" do
      references =
        for ref <- @kase["references"], do: Map.new(ref, fn {k, v} -> {String.to_atom(k), v} end)

      violations =
        case @kase do
          %{"plan" => plan, "changed" => changed} ->
            Structure.plan_check(@kase["structure"], plan, changed, references)

          _structure_only ->
            Structure.check(@kase["structure"], references)
        end

      found =
        for v <- violations,
            do: %{
              "rule" => v.rule,
              "from" => v.from,
              "to" => v.to,
              "file" => v.file,
              "line" => v.line
            }

      assert Enum.sort_by(found, &inspect/1) == Enum.sort_by(@kase["expect"], &inspect/1)
    end
  end

  test "a violation says what was used, where, and what is allowed" do
    structure = hd(@cases)["structure"]

    [violation] =
      Structure.check(structure, [
        %{
          from_file: "lib/app/accounts/plan.ex",
          from_name: "App.Accounts.Plan",
          to_name: "App.Billing",
          to_file: "lib/app/billing.ex",
          line: 7
        }
      ])
      |> Enum.filter(&(&1.rule == "not-allowed"))

    assert violation.message ==
             "accounts uses App.Billing of billing; accounts may depend on nothing"
  end

  test "the SARIF log names the tool, its rules and each violation's place" do
    violations = [
      %{
        rule: "not-allowed",
        message: "a uses B of b",
        file: "lib/a.ex",
        line: 3,
        from: "a",
        to: "b"
      },
      %{rule: "cycle", message: "a -> b -> a", file: nil, line: nil, from: "a", to: nil}
    ]

    assert %{
             "runs" => [
               %{
                 "tool" => %{"driver" => %{"name" => "structure", "rules" => rules}},
                 "results" => [first, second]
               }
             ]
           } =
             Structure.sarif(violations)

    assert "not-exported" in Enum.map(rules, & &1["id"])

    assert %{
             "ruleId" => "not-allowed",
             "level" => "error",
             "locations" => [%{"physicalLocation" => place}]
           } = first

    assert place == %{
             "artifactLocation" => %{"uri" => "lib/a.ex"},
             "region" => %{"startLine" => 3}
           }

    refute is_map_key(second, "locations")
  end

  test "a name belongs to its longest namespace, else to the first module whose paths hold its file" do
    structure = %{
      "modules" => [
        %{"name" => "app", "namespaces" => ["App"]},
        %{"name" => "billing", "namespaces" => ["App.Billing"]},
        %{"name" => "tasks", "paths" => ["lib/mix/**"]}
      ]
    }

    assert Structure.module_of(structure, "lib/app/billing/x.ex", "App.Billing.X") == "billing"
    assert Structure.module_of(structure, "lib/app/billingx.ex", "App.Billingx") == "app"
    assert Structure.module_of(structure, "lib/mix/tasks/seed.ex", "Mix.Tasks.Seed") == "tasks"
    assert Structure.module_of(structure, "lib/other.ex", "Other") == nil
  end
end
