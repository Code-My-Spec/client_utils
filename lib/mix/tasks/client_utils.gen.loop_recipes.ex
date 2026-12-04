defmodule Mix.Tasks.ClientUtils.Gen.LoopRecipes do
  @shortdoc "Install the CodeMySpec loop's just recipes as loop.just"

  @moduledoc """
  Writes `loop.just` beside the project's `justfile`: the recipes the
  CodeMySpec loop calls (`copy-setup`, `copy-teardown`, `run`, `certify`).

      mix client_utils.gen.loop_recipes

  Run it again after upgrading client_utils to take the new recipes; it
  overwrites `loop.just` and never touches `justfile`. The justfile needs
  these two lines, once, and may then define any of the recipes itself to
  replace the shared one:

      set allow-duplicate-recipes
      import 'loop.just'

  A justfile that also imports client_utils' `ci.just` imports `loop.just`
  first: of two imports defining one recipe, the first wins, and ci.just's
  `certify` runs only the static checks.

  The base recipes suit a Phoenix app with spex: `copy-setup` installs
  `assets/`' npm packages when `assets/package.json` exists, and `run` and
  `certify` run `mix assets.build` before the spex when `mix.exs` defines that
  alias. A project with neither runs none of it.
  """

  use Mix.Task

  @lines ["set allow-duplicate-recipes", "import 'loop.just'"]

  @impl true
  def run(_argv) do
    File.cp!(Application.app_dir(:client_utils, "priv/loop.just"), "loop.just")
    Mix.shell().info("wrote loop.just")

    justfile = if File.exists?("justfile"), do: File.read!("justfile"), else: ""

    case Enum.reject(@lines, &String.contains?(justfile, &1)) do
      [] -> :ok
      missing -> Mix.shell().info("add to the top of justfile:\n\n" <> Enum.join(missing, "\n"))
    end

    if ci_just_first?(justfile) do
      Mix.shell().info(
        "move import 'loop.just' above the ci.just import: the first import wins, " <>
          "and ci.just's certify runs only the static checks"
      )
    end
  end

  defp ci_just_first?(justfile) do
    lines = String.split(justfile, "\n")
    ci = Enum.find_index(lines, &(&1 =~ ~r/^\s*import\??\s.*ci\.just/))
    loop = Enum.find_index(lines, &(&1 =~ ~r/^\s*import\??\s+'loop\.just'/))
    ci != nil and loop != nil and ci < loop
  end
end
