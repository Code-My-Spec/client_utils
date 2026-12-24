# For every source file of a Mix project: the test files `mix test --stale` would run again if that file changed.
#
#     MIX_ENV=test mix run --no-start deps/client_utils/priv/test_impact.exs [--times ctrf.json]... [test glob]...
#
# Prints tab-separated rows, widest reach first: test files, % of test files, seconds, % of test time, file.
# Seconds come from CTRF reports (`--times`, the newest wins); without one they are 0. Test files are the project's
# own (`test_paths` and `test_pattern`) plus any glob given, e.g. "test/spex/**/*_spex.exs".
#
# It compiles the test files and runs none of them. The rule is the one in Mix.Compilers.Test: a changed file makes
# its modules stale, then every module that refers to a stale one at compile time, by export or at run time, and a
# test file runs when it refers to any of them. mix.exs, config/ and test_helper.exs run everything and are not rows.
require Mix.Compilers.Elixir, as: CE

{opts, globs} = OptionParser.parse!(System.argv(), strict: [times: :keep])
config = Mix.Project.config()

tests =
  for(p <- config[:test_paths] || ["test"], f <- Path.wildcard("#{p}/**/#{config[:test_pattern] || "*_test.exs"}"), do: f)
  |> Kernel.++(Enum.flat_map(globs, &Path.wildcard/1))
  |> Enum.uniq()

seconds =
  for path <- Keyword.get_values(opts, :times), reduce: %{} do
    acc ->
      for(t <- JSON.decode!(File.read!(path))["results"]["tests"], do: {t["filePath"], (t["duration"] || 0) / 1000})
      |> Enum.group_by(&elem(&1, 0), &elem(&1, 1))
      |> Map.new(fn {file, times} -> {file, Enum.sum(times)} end)
      |> then(&Map.merge(acc, &1))
  end

# What each test file refers to, read the way `mix test --stale` reads it.
ExUnit.start(autorun: false)
{:ok, seen} = Agent.start_link(fn -> %{} end)
cwd = File.cwd!()
add = fn file, mods, ext -> Agent.update(seen, &Map.update(&1, Path.relative_to(file, cwd), {mods, ext}, fn {m, e} -> {m ++ mods, e ++ ext} end)) end

{:ok, _, _} =
  Kernel.ParallelCompiler.require(tests,
    return_diagnostics: true,
    each_module: fn file, mod, _ -> add.(file, [], for(f <- Module.get_attribute(mod, :external_resource) || [], do: Path.relative_to(f, cwd))) end,
    each_file: fn file, lexical ->
      {c, e, r, _} = Kernel.LexicalTracker.references(lexical)
      add.(file, c ++ e ++ r, [])
    end
  )

refs = Agent.get(seen, & &1, :infinity)
missing = tests -- Map.keys(refs)
missing == [] || raise "no references read for #{inspect(missing)}"

[manifest] = Mix.Tasks.Compile.Elixir.manifests()
{modules, sources} = CE.read_manifest(manifest)
owners = Map.new(modules, fn {mod, CE.module(sources: files)} -> {mod, files} end)

# file -> the source files that refer to one of its modules, and the tests that do.
edges = fn pairs ->
  for {user, mods} <- pairs, mod <- mods, file <- Map.get(owners, mod, []), file != user, reduce: %{} do
    acc -> Map.update(acc, file, MapSet.new([user]), &MapSet.put(&1, user))
  end
end

used_by = edges.(for {file, CE.source(compile_references: c, export_references: e, runtime_references: r)} <- sources, do: {file, c ++ e ++ r})
tested_by = edges.(for {file, {mods, _}} <- refs, do: {file, mods})

reach = fn start ->
  Stream.unfold({start, MapSet.new(start)}, fn
    {[], _} -> nil
    {[file | rest], done} ->
      new = Enum.reject(Map.get(used_by, file, []), &(&1 in done))
      {file, {new ++ rest, Enum.into(new, done)}}
  end)
  |> Enum.to_list()
end

# A file that is no module (a template, a data file) reaches what declares it an external resource.
path = fn {p, _} -> p; {p, _, _} -> p; p -> p end
externals =
  for({file, CE.source(external: ext)} <- sources, x <- ext, do: {path.(x), {:source, file}}) ++
    for({test, {_, ext}} <- refs, x <- ext, do: {x, {:test, test}})

rows =
  for({file, _} <- sources, do: {file, [file], []}) ++
    for {file, users} <- Enum.group_by(externals, &elem(&1, 0), &elem(&1, 1)), not is_map_key(sources, file) do
      {file, for({:source, s} <- users, do: s), for({:test, t} <- users, do: t)}
    end

total = Enum.sum(for t <- tests, do: Map.get(seconds, t, 0))
pct = fn part, whole -> if whole > 0, do: Float.round(part * 100 / whole, 1), else: 0.0 end

rows
|> Enum.map(fn {file, starts, direct} ->
  hit = for(f <- reach.(starts), t <- Map.get(tested_by, f, []), into: MapSet.new(direct), do: t)
  secs = Enum.sum(for t <- hit, do: Map.get(seconds, t, 0))
  {MapSet.size(hit), secs, file}
end)
|> Enum.sort_by(fn {n, secs, file} -> {-secs, -n, file} end)
|> Enum.each(fn {n, secs, file} ->
  IO.puts(Enum.join([n, pct.(n, length(tests)), Float.round(secs / 1, 1), pct.(secs, total), file], "\t"))
end)

IO.puts(:stderr, "#{length(rows)} files, #{length(tests)} test files, #{Float.round(total / 1, 1)} s of test time known")
