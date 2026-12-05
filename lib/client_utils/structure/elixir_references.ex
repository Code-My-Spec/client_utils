defmodule ClientUtils.Structure.ElixirReferences do
  @moduledoc """
  An Elixir project's real references, for `ClientUtils.Structure.check/2`:
  what the `:structure` compiler (`Mix.Tasks.Compile.Structure`) recorded as
  the project compiled, every call, macro use, import and struct expansion
  with its file and line.

  An alias only named (`alias App.Billing` unused, or a module passed as a
  value) is left out unless `aliases: true`.
  """

  @doc """
  The project's references as the structure check takes them, or
  `{:error, reason}` when the project has not compiled with `:structure`.
  """
  @spec read(keyword()) :: {:ok, [ClientUtils.Structure.ref()]} | {:error, String.t()}
  def read(opts \\ []) do
    app = Mix.Project.config()[:app]

    case Mix.Tasks.Compile.Structure.references() do
      nil ->
        {:error,
         "no references are recorded: put `:structure` before `:elixir` in `compilers` in mix.exs, and compile"}

      recorded ->
        Application.load(app)
        own = MapSet.new(Application.spec(app, :modules) || [])
        externals = externals(app)
        root = File.cwd!()

        references =
          for ref <- recorded,
              MapSet.member?(own, ref.from),
              ref.to != ref.from,
              ref.type != :alias or opts[:aliases] == true,
              not protocol_pair?(ref.from, ref.to),
              from_file = source(ref.from, root),
              uniq: true do
            %{
              from_file: from_file,
              # A use that a macro wrote is told at the module, not in the macro's file.
              line: if(Path.relative_to(ref.file, root) == from_file, do: ref.line),
              from_name: inspect(home(ref.from)),
              to_name: inspect(ref.to),
              to_file: if(MapSet.member?(own, ref.to), do: source(ref.to, root)),
              external: if(MapSet.member?(own, ref.to), do: nil, else: externals[ref.to])
            }
          end

        {:ok, references}
    end
  end

  # An implementation and its protocol name each other by construction.
  defp protocol_pair?(from, to), do: impl_of(from) == to or impl_of(to) != nil

  # A protocol implementation lives with the type it is for.
  defp home(module) do
    if impl_of(module) && is_atom(module.__impl__(:for)), do: module.__impl__(:for), else: module
  end

  defp impl_of(module) do
    if Code.ensure_loaded?(module) and function_exported?(module, :__impl__, 1),
      do: module.__impl__(:protocol)
  end

  defp source(module, root) do
    with {:module, _} <- Code.ensure_loaded(module),
         "" <> _ = source <- to_string(module.module_info(:compile)[:source] || "") do
      Path.relative_to(source, root)
    else
      _unknown -> nil
    end
  end

  # Each dependency's modules, by the dependency's name.
  defp externals(app) do
    for dep <- Mix.Project.deps_apps() -- [app],
        _ = Application.load(dep),
        module <- Application.spec(dep, :modules) || [],
        into: %{},
        do: {module, to_string(dep)}
  end
end
