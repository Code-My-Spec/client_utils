defmodule Mix.Tasks.ClientUtils.Enforcer do
  @shortdoc "Fails unless every latched scenario and journey stage has a tagged test"

  @moduledoc """
  Holds what is latched to its tests (`ClientUtils.Enforcer`).

      mix client_utils.enforcer [--format sarif]
      mix client_utils.enforcer latch story <story file name, no extension>
      mix client_utils.enforcer latch journey <journey file name, no extension>

  With no arguments it prints one line per latched scenario or stage no test
  that runs is tagged with, and exits 1 when there is any; `--format sarif`
  also prints them as SARIF on stdout. `latch` sets `latch: true` on a story's
  enforced scenarios or a journey's stages: the loop calls it when that build
  starts.
  """
  use Mix.Task

  alias ClientUtils.Enforcer

  @impl true
  def run(["latch", kind, name]) when kind in ["story", "journey"] do
    folder = if kind == "story", do: "stories", else: "journeys"

    case Enforcer.latch(
           String.to_atom(kind),
           Path.join([".code_my_spec", folder, name <> ".yml"])
         ) do
      {:ok, count} -> Mix.shell().info("latched #{count} of #{kind} #{name}")
      {:error, reason} -> Mix.raise(reason)
    end
  end

  def run(argv) when argv in [[], ["--format", "sarif"]] do
    if Mix.env() != :test,
      do: Mix.raise("mix client_utils.enforcer reads the tests: run it with MIX_ENV=test")

    Mix.Task.run("compile")
    missing = Enforcer.missing(Enforcer.load())

    # The findings go to stderr either way, so stdout stays the SARIF alone.
    for {file, text} <- missing, do: Mix.shell().error("#{file}: #{text}")
    if argv != [], do: IO.puts(Jason.encode!(Enforcer.sarif(missing)))
    if missing != [], do: exit({:shutdown, 1})
  end

  def run(_argv),
    do:
      Mix.raise("usage: mix client_utils.enforcer [--format sarif] | latch story|journey <name>")
end
