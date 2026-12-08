defmodule Mix.Tasks.ClientUtils.Enforcer do
  @shortdoc "Fails unless every latched, enforced scenario has a tagged test"

  @moduledoc """
  Holds latched scenarios to their tests (`ClientUtils.Enforcer`).

      mix client_utils.enforcer
      mix client_utils.enforcer latch story <story file name, no extension>

  With no arguments it prints one line per scenario marked `enforce: true` and
  `latch: true` that no test tags with `@tag criterion: "<id>"`, and exits 1
  when there is any. `latch story <name>` sets `latch: true` on that story's
  enforced scenarios: the loop calls it when the story's build starts.
  """
  use Mix.Task

  alias ClientUtils.Enforcer

  @impl true
  def run([]) do
    if Mix.env() != :test,
      do: Mix.raise("mix client_utils.enforcer reads the tests: run it with MIX_ENV=test")

    Mix.Task.run("compile")

    case Enforcer.missing(Enforcer.load()) do
      [] ->
        :ok

      missing ->
        for {file, id} <- missing,
            do:
              Mix.shell().error(
                "#{file}: latched scenario #{id} has no test tagged criterion: \"#{id}\""
              )

        exit({:shutdown, 1})
    end
  end

  def run(["latch", "story", name]) do
    case Enforcer.latch(Path.join(".code_my_spec/stories", name <> ".yml")) do
      {:ok, count} -> Mix.shell().info("latched #{count} scenarios of #{name}")
      {:error, reason} -> Mix.raise(reason)
    end
  end

  def run(_argv), do: Mix.raise("usage: mix client_utils.enforcer [latch story <name>]")
end
