defmodule Mix.Tasks.ClientUtils.Hosting.Chmod do
  @shortdoc "Makes the release scripts the hosting installer wrote executable"

  @moduledoc """
  Makes the given files executable. `mix client_utils.hosting.install` and
  `mix client_utils.hosting.upgrade` queue it after writing the release
  scripts, since Igniter writes a file's content and not its mode.
  """

  use Mix.Task

  @impl true
  def run(paths) do
    for path <- paths, File.exists?(path), do: File.chmod!(path, 0o755)
  end
end
