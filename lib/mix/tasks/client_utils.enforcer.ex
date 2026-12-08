defmodule Mix.Tasks.ClientUtils.Enforcer do
  @shortdoc "Fails unless every latched, enforced scenario has a tagged test"

  @moduledoc """
  Holds latched scenarios to their tests (`ClientUtils.Enforcer`).

      mix client_utils.enforcer [--format sarif]
      mix client_utils.enforcer latch story <story file name, no extension>

  With no arguments it prints one line per scenario marked `enforce: true` and
  `latch: true` that no test tags with `@tag criterion: "<id>"`, and exits 1
  when there is any. `--format sarif` also prints them as SARIF on stdout. `latch story <name>` sets `latch: true` on that story's
  enforced scenarios: the loop calls it when the story's build starts.
  """
  use Mix.Task

  alias ClientUtils.Enforcer

  @impl true
  def run(["latch", "story", name]) do
    case Enforcer.latch(Path.join(".code_my_spec/stories", name <> ".yml")) do
      {:ok, count} -> Mix.shell().info("latched #{count} scenarios of #{name}")
      {:error, reason} -> Mix.raise(reason)
    end
  end

  def run(argv) when argv in [[], ["--format", "sarif"]] do
    if Mix.env() != :test,
      do: Mix.raise("mix client_utils.enforcer reads the tests: run it with MIX_ENV=test")

    Mix.Task.run("compile")
    missing = Enforcer.missing(Enforcer.load())

    # The findings go to stderr either way, so stdout stays the SARIF alone.
    for {file, id} <- missing, do: Mix.shell().error("#{file}: #{Enforcer.message(id)}")
    if argv != [], do: IO.puts(Jason.encode!(Enforcer.sarif(missing)))
    if missing != [], do: exit({:shutdown, 1})
  end

  def run(_argv),
    do: Mix.raise("usage: mix client_utils.enforcer [--format sarif] | latch story <name>")
end
