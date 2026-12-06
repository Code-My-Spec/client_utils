defmodule Mix.Tasks.ClientUtils.Structure do
  @moduledoc """
  Checks the project's code against its structure file
  (`.code_my_spec/architecture/structure.json`, see `ClientUtils.Structure`),
  and exits 1 when a reference breaks it.

      mix client_utils.structure
      mix client_utils.structure --format sarif
      mix client_utils.structure --file path/to/structure.json --aliases

  A project with no structure file has nothing to check: it says so and exits
  0, writing nothing, so no evidence claims a pass. With one, a project whose
  references cannot be read fails, saying why.
  """
  @shortdoc "Checks the code against the project's structure file"

  use Mix.Task

  alias ClientUtils.Structure

  @file_path ".code_my_spec/architecture/structure.json"

  @impl true
  def run(args) do
    {opts, _rest, _invalid} =
      OptionParser.parse(args,
        strict: [
          format: :string,
          file: :string,
          aliases: :boolean,
          plan: :string,
          changed: :string
        ]
      )

    path = opts[:file] || @file_path

    if File.exists?(path) do
      Mix.Task.run("loadpaths")

      with {:ok, structure} <- Structure.read(path),
           {:ok, references} <- Structure.ElixirReferences.read(aliases: opts[:aliases]) do
        violations = violations(structure, references, opts[:plan], opts[:changed])
        report(violations, opts[:format])
        if violations != [], do: exit({:shutdown, 1})
      else
        {:error, reason} -> Mix.raise("structure: #{reason}")
      end
    else
      Mix.shell().info("structure: not available, the project has no #{path}")
    end
  end

  defp violations(structure, references, nil, _changed),
    do: Structure.check(structure, references)

  # With a plan, only the plan is judged: the files in `changed`, one a line.
  defp violations(structure, references, plan, changed) do
    with {:ok, text} <- File.read(plan),
         {:ok, %{} = plan} <- Jason.decode(text),
         {:ok, files} <- File.read(changed || "") do
      Structure.plan_check(structure, plan, String.split(files, "\n", trim: true), references)
    else
      _unread -> Mix.raise("structure: --plan needs a plan file (JSON) and --changed a file list")
    end
  end

  defp report(violations, "sarif"), do: IO.puts(Jason.encode!(Structure.sarif(violations)))

  defp report([], _text), do: Mix.shell().info("structure: the code keeps to the structure file")

  defp report(violations, _text) do
    for v <- violations do
      where = [v.file, v.line] |> Enum.reject(&is_nil/1) |> Enum.join(":")
      Mix.shell().error("#{where} [#{v.rule}] #{v.message}")
    end

    Mix.shell().error("structure: #{length(violations)} violation(s)")
  end
end
