defmodule Mix.Tasks.ClientUtils.Hosting.Callers do
  @shortdoc "Writes the hosting workflow callers, at this version's pin, into a directory"

  @moduledoc """
  Writes the four thin workflow callers (`provision-environment`, `deploy`,
  `backup`, `restore`), pinned to this version's workflows-v<N> tag, into a
  directory.

      mix client_utils.hosting.callers <directory>

  CodeMySpec's hosting plugin keeps its copies in step with it. An app takes
  its callers from `mix client_utils.hosting.install`. Needs no Igniter.
  """

  use Mix.Task

  alias ClientUtils.Hosting

  @impl true
  def run([dir]) do
    File.mkdir_p!(dir)

    for name <- Hosting.callers() do
      File.write!(Path.join(dir, "#{name}.yml"), Hosting.caller(name, Hosting.pin()))
    end
  end

  def run(_), do: Mix.raise("usage: mix client_utils.hosting.callers <directory>")
end
