defmodule Mix.Tasks.Compile.Structure do
  @moduledoc """
  Records which module uses which as the project compiles, for the structure
  check (`mix client_utils.structure`). It judges nothing and never fails a
  compile. Put it before `:elixir`:

      compilers: [:structure] ++ Mix.compilers()

  Every call, macro use, import, struct expansion and named alias in a module
  body is kept, with its file and line, in the manifest
  `compile.structure_references`. A module compiled again replaces its own
  entries; a module that is gone loses them.
  """
  @shortdoc "Records module references for the structure check"

  use Mix.Task.Compiler

  @table __MODULE__
  @manifest "compile.structure_references"

  @impl true
  def run(_argv) do
    if :ets.whereis(@table) == :undefined do
      :ets.new(@table, [:named_table, :public, :duplicate_bag, write_concurrency: true])
    end

    tracers = Code.get_compiler_option(:tracers)
    unless __MODULE__ in tracers, do: Code.put_compiler_option(:tracers, [__MODULE__ | tracers])

    Mix.Task.Compiler.after_compiler(:app, &flush/1)
    {:noop, []}
  end

  @impl true
  def manifests, do: [manifest()]

  @impl true
  def clean, do: File.rm(manifest())

  @doc "The manifest's path."
  @spec manifest() :: String.t()
  def manifest, do: Path.join(Mix.Project.manifest_path(), @manifest)

  @doc """
  The recorded references, each `%{from:, to:, file:, line:, type:}` with
  modules as atoms, or nil when the project has never compiled with this
  compiler.
  """
  @spec references() :: [map()] | nil
  def references do
    case File.read(manifest()) do
      {:ok, binary} ->
        for {from, refs} <- :erlang.binary_to_term(binary),
            {to, file, line, type} <- refs,
            do: %{from: from, to: to, file: file, line: line, type: type}

      {:error, _} ->
        nil
    end
  end

  @doc false
  def trace({:on_module, _bytecode, _ignore}, env), do: keep({env.module, :compiled})

  def trace({type, meta, to, _name, _arity}, env)
      when type in [:remote_function, :remote_macro, :imported_function, :imported_macro],
      do: record(env, to, meta, :call)

  def trace({:struct_expansion, meta, to, _keys}, env), do: record(env, to, meta, :struct)
  def trace({:alias_reference, meta, to}, env), do: record(env, to, meta, :alias)
  def trace(_event, _env), do: :ok

  defp record(%{module: nil}, _to, _meta, _type), do: :ok
  defp record(%{module: same}, same, _meta, _type), do: :ok

  defp record(env, to, meta, type),
    do: keep({env.module, {to, env.file, Keyword.get(meta, :line, env.line), type}})

  # The table goes with the process that ran this compiler, and the tracer stays. Seen live: a running app that
  # reloads its code, which runs `:elixir` alone, then refused every edit.
  defp keep(entry) do
    if :ets.whereis(@table) != :undefined, do: :ets.insert(@table, entry)
    :ok
  end

  defp flush({status, diagnostics}) do
    app = Mix.Project.config()[:app]
    Application.unload(app)
    Application.load(app)
    present = MapSet.new(Application.spec(app, :modules) || [])

    kept =
      case File.read(manifest()) do
        {:ok, binary} -> :erlang.binary_to_term(binary)
        {:error, _} -> %{}
      end

    fresh =
      @table
      |> :ets.tab2list()
      |> Enum.group_by(&elem(&1, 0), &elem(&1, 1))
      |> Map.new(fn {from, refs} -> {from, Enum.uniq(refs -- [:compiled])} end)

    :ets.delete_all_objects(@table)

    merged =
      kept |> Map.merge(fresh) |> Map.filter(fn {from, _} -> MapSet.member?(present, from) end)

    File.mkdir_p!(Path.dirname(manifest()))
    File.write!(manifest(), :erlang.term_to_binary(merged))
    {status, diagnostics}
  end
end
