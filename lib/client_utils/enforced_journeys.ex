defmodule ClientUtils.EnforcedJourneys do
  @moduledoc """
  Which journeys are enforced: those a landing merge named in a
  `Journey-Enforced: <slug>` trailer. The loop's promote writes it when a
  journey lands, and history is the one place a branch cannot take it back, so
  no file, flag or record says it. A journey no trailer names is planned: its
  file may sit on main, with no walk, while it is written.
  """

  @doc "The slugs enforced in the history of HEAD, in the repository `dir` is in."
  @spec slugs(String.t()) :: MapSet.t(String.t())
  def slugs(dir \\ ".") do
    if git(dir, ~w(rev-parse --is-shallow-repository)) == {"true\n", 0},
      do:
        raise("""
        which journeys are enforced is read from history, and this checkout is shallow: \
        fetch all of it (actions/checkout `fetch-depth: 0`)
        """)

    case git(dir, ["log", "--format=%(trailers:key=Journey-Enforced,valueonly)"]) do
      {out, 0} -> out |> String.split() |> MapSet.new()
      # No repository, or no commit yet: nothing has landed.
      _none -> MapSet.new()
    end
  end

  defp git(dir, args), do: System.cmd("git", args, cd: dir, stderr_to_stdout: true)
end
