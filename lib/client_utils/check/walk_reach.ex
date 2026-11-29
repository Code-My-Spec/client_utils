# Compiled only where the project has credo (an optional dependency).
if Code.ensure_loaded?(Credo.Check) do
  defmodule ClientUtils.Check.WalkReach do
    @moduledoc """
    Credo check that keeps a journey walk, a spec and the steps they share in
    front of the screens.
    """

    use Credo.Check,
      id: "CMS0005",
      base_priority: :high,
      category: :warning,
      param_defaults: [allowed: []],
      explanations: [
        check: """
        A journey walk (`test/journeys/**/*_test.exs`) or a spec
        (`test/specs/**/*_test.exs`) calls only the walk's own surface:
        `JourneySteps.*`, `JourneyWorld`, `JourneyCase`, PhoenixTest and a few
        pure modules (`String`, `Enum`, `Map`, `Regex`, `URI`, `Base`, `Jason`,
        `:crypto`).

        The project's Boundary stops references into the app; this check stops
        the rest: `Req.Test`, `:sys`, `Process`, `send`, `apply`, and
        PhoenixTest's `unwrap`, each a way to change or read the app without a
        person's door.

        And no line of a walk, a spec or a shared step
        (`test/support/journeys/journey_steps`) may mention the configuration,
        `apply(`, `Code.`, `Module.concat`, Ecto, `unwrap(`, a quoted module
        atom, or `rescue`/`try`, which would let a failed check pass. Nor a
        literal `@example.com` address: two tests sharing one deadlock each
        other in Postgres.

        A walk that needs something else adds it to `JourneySteps` (a screen)
        or `JourneyWorld` (the outside world).
        """,
        params: [allowed: "More modules a walk or spec may call."]
      ]

    @allowed [
      JourneyWorld,
      JourneyCase,
      PhoenixTest,
      String,
      Enum,
      Map,
      Regex,
      URI,
      Base,
      Jason,
      # String interpolation and `map[key]` expand to these.
      Kernel,
      Access
    ]
    @allowed_erlang [:crypto, :timer]
    @denied_local [:apply, :unwrap, :send, :spawn, :spawn_link, :spawn_monitor]

    @forbidden ~r/Application\.put_env|Application\.get_env|:application\b|\bapply\(|\bCode\.|Module\.concat|\bEcto\.|\bunwrap\(|\brescue\b|\btry do\b|:"Elixir\.|"[^"#]*@example\.com"/

    @walk ~r{(^|/)test/(journeys|specs)/.+\.exs?$}
    @step ~r{(^|/)test/support/journeys/journey_steps(\.ex|/.+\.ex)$}

    @doc false
    @impl true
    def run(%SourceFile{filename: filename} = source_file, params) do
      walk? = filename =~ @walk

      if walk? or filename =~ @step do
        ctx = %{
          issue_meta: Context.build(source_file, params, __MODULE__),
          issues: [],
          allowed: @allowed ++ Params.get(params, :allowed, __MODULE__)
        }

        ctx = Enum.reduce(lines(SourceFile.source(source_file)), ctx, &add_line/2)
        if walk?, do: Credo.Code.prewalk(source_file, &traverse/2, ctx).issues, else: ctx.issues
      else
        []
      end
    end

    @doc "The `{line, number}` pairs of `text` that reach behind the screens by name."
    def lines(text) do
      text
      |> String.split("\n")
      |> Enum.with_index(1)
      |> Enum.filter(fn {line, _} -> Regex.match?(@forbidden, line) end)
    end

    defp add_line({line, number}, ctx) do
      issue =
        format_issue(ctx.issue_meta,
          message:
            "A journey walk, spec or step may not mention `#{Regex.run(@forbidden, line) |> hd()}`: " <>
              "it reaches the app only through the screens.",
          trigger: Regex.run(@forbidden, line) |> hd(),
          line_no: number
        )

      %{ctx | issues: [issue | ctx.issues]}
    end

    defp traverse({{:., _, [{:__aliases__, meta, parts}, fun]}, _, _} = ast, ctx)
         when is_list(parts) do
      module = Module.concat(parts)

      if allowed?(module, parts, ctx) and {module, fun} != {PhoenixTest, :unwrap} and
           not (module == Kernel and fun in @denied_local),
         do: {ast, ctx},
         else: {ast, add_issue(ctx, meta, "#{inspect(module)}.#{fun}")}
    end

    defp traverse({{:., meta, [erl, fun]}, _, _} = ast, ctx) when is_atom(erl) do
      # Interpolation and `map[key]` expand to `Kernel`/`Access` as bare atoms.
      if erl in @allowed_erlang or (erl in [Kernel, Access] and fun not in @denied_local),
        do: {ast, ctx},
        else: {ast, add_issue(ctx, meta, "#{inspect(erl)}.#{fun}")}
    end

    defp traverse({fun, meta, args} = ast, ctx) when fun in @denied_local and is_list(args),
      do: {ast, add_issue(ctx, meta, "#{fun}/#{length(args)}")}

    defp traverse(ast, ctx), do: {ast, ctx}

    defp allowed?(_module, [:JourneySteps | _], _ctx), do: true
    defp allowed?(module, _parts, ctx), do: module in ctx.allowed

    defp add_issue(ctx, meta, trigger) do
      issue =
        format_issue(ctx.issue_meta,
          message:
            "A journey walk or spec may not call `#{trigger}`: it reaches the app only through " <>
              "JourneySteps (screens) and JourneyWorld (the outside world).",
          trigger: trigger,
          line_no: meta[:line]
        )

      %{ctx | issues: [issue | ctx.issues]}
    end
  end
end
