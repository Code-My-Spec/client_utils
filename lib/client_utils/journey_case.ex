# Compiled only where the project has phoenix_test (an optional dependency).
if Code.ensure_loaded?(PhoenixTest) do
  defmodule ClientUtils.JourneyCase do
    @moduledoc """
    The case for a journey's walk: one file per journey (`@moduletag journey:
    "<slug>"`), one test per stage (`@tag stage: "<id>"`), in the order of the
    journey's `.code_my_spec/journeys/<slug>.yml`. `ClientUtils.Check.JourneyCoverage`
    holds the file to the YAML.

    The project names its own case, which the walks `use`:

        defmodule JourneyCase do
          use ClientUtils.JourneyCase,
            otp_app: :my_app,
            router: MyAppWeb.Router,
            sandbox: &MyApp.DataCase.setup_sandbox/1
        end

    `sandbox` takes `%{async: false}` and checks the repo out for the file.

    The stages run in file order (`--seed 0`) on one of two PhoenixTest drivers:

      * LiveView (the default, fast): one SQL sandbox for the whole file. A view
        dies with the stage that mounted it, so each stage reopens the page the
        one before it left, with the same cookies.
      * One real Chromium session for the whole file: the local endpoint under
        `CMS_E2E=1`, or a deployed app under `CMS_JOURNEY_BASE_URL`.

    A stage starts from `ctx.conn` and hands its session, and anything a later
    stage reads, to the next with `keep/3`. A stage that did not keep (it failed)
    fails every later stage at once, naming it. What a walk makes for its whole
    run (the fakes, a teardown) belongs in the file's own `setup_all`: an
    `on_exit` in a stage runs when that stage ends.

    In the browser the repo is a real pool the endpoint's processes must see, so
    no sandbox owner is started.
    """
    # A project without Swoosh has no mailbox to share.
    @compile {:no_warn_undefined, Swoosh.TestAssertions}

    alias ClientUtils.{JourneyRemote, JourneyStage}
    alias PhoenixTest.Playwright

    defmacro __using__(opts) do
      quote do
        defmacro __using__(_), do: ClientUtils.JourneyCase.walk(__MODULE__)

        def open(ctx), do: ClientUtils.JourneyCase.open(ctx, unquote(opts))
        def resume(ctx), do: ClientUtils.JourneyCase.resume(ctx, unquote(opts))
        defdelegate keep(session, ctx), to: ClientUtils.JourneyCase
        defdelegate keep(session, ctx, more), to: ClientUtils.JourneyCase
        defdelegate browser?, to: ClientUtils.JourneyCase
      end
    end

    @doc false
    def walk(case_module) do
      quote do
        use ExUnit.Case, async: false
        import PhoenixTest
        import unquote(case_module), only: [keep: 2, keep: 3]

        setup_all ctx, do: unquote(case_module).open(ctx)
        setup ctx, do: unquote(case_module).resume(ctx)
      end
    end

    @doc "Whether this run drives a real browser rather than the LiveView driver."
    def browser?, do: System.get_env("CMS_E2E") in ~w(1 true) or JourneyRemote.remote?()

    @doc "Opens the file's one session, and the walk that carries it between stages."
    def open(ctx, opts) do
      # Any other seed shuffles the stages, and each one starts from the last.
      ExUnit.configuration()[:seed] == 0 ||
        raise "a journey's stages run in file order: run it with --seed 0"

      Req.Test.set_req_test_to_shared(ctx)
      previous = Application.fetch_env(:client_utils, :ctrf_extra)
      Application.put_env(:client_utils, :ctrf_extra, driver())
      ExUnit.Callbacks.on_exit(fn -> restore(:client_utils, :ctrf_extra, previous) end)

      state = %{conn: session(browser?(), ctx, opts), slides: [], running: nil, kept: nil}
      %{walk: ExUnit.Callbacks.start_supervised!({Agent, fn -> state end}, id: __MODULE__)}
    end

    # Lands in the CTRF report's environment, so the proof says what it ran on.
    defp driver do
      cond do
        JourneyRemote.remote?() ->
          %{
            "codemyspec.journey.driver" => "chromium",
            "codemyspec.journey.target" => Application.fetch_env!(:phoenix_test, :base_url)
          }

        browser?() ->
          %{"codemyspec.journey.driver" => "chromium"}

        true ->
          %{"codemyspec.journey.driver" => "liveview"}
      end
    end

    defp session(true, ctx, opts) do
      hold_off_sandbox(Keyword.fetch!(opts, :otp_app))
      [browser_id: browser_id] = Playwright.Case.do_setup_all(ctx)

      config =
        ctx |> Map.take(Playwright.Config.setup_keys()) |> Playwright.Config.validate!()

      Playwright.Case.new_session(config, Map.put(ctx, :browser_id, browser_id))
    end

    defp session(false, _ctx, opts) do
      Keyword.fetch!(opts, :sandbox).(%{async: false})
      Phoenix.ConnTest.build_conn()
    end

    @doc "A stage's setup: what the stage before it kept, unless that stage did not pass."
    def resume(ctx, opts) do
      if Code.ensure_loaded?(Swoosh.TestAssertions),
        do: Swoosh.TestAssertions.set_swoosh_global(ctx)

      ctx.walk |> Agent.get(& &1) |> go_on(ctx, Keyword.fetch!(opts, :router))
    end

    defp go_on(%{running: stage, kept: kept}, _ctx, _router) when stage != kept,
      do: ExUnit.Assertions.flunk("stage #{stage} did not pass, so this stage cannot start")

    defp go_on(state, ctx, router) do
      Agent.update(ctx.walk, &%{&1 | running: ctx[:stage]})
      state |> Map.drop([:running, :kept, :slides]) |> Map.update!(:conn, &reopen(&1, router))
    end

    @doc """
    Ends a stage: hands `session`, and `more`, to the stages after it, and with
    `CMS_JOURNEY_SLIDES_DIR` set saves the stage's screenshot as the journey's
    next slide.
    """
    def keep(session, ctx, more \\ %{})

    # Seen live: a journey whose stages only read a file kept the bare conn, and
    # every slide of its demo was a white page that a person approved.
    # shortcut: only the LiveView driver is caught, a browser walk left on a
    # blank tab is not; compare the screenshot with a blank one when that is seen.
    def keep(%Plug.Conn{}, ctx, _more) do
      raise ArgumentError,
            "stage #{inspect(ctx.stage)} ended without opening a page, so its slide would be " <>
              "blank. A stage shows what it claims on a page of the app: visit it, assert on " <>
              "it, and keep that session."
    end

    def keep(session, ctx, more) do
      name = ctx.test |> Atom.to_string() |> String.replace_prefix("test ", "")
      slides = JourneyStage.slide(Agent.get(ctx.walk, & &1.slides), session, ctx.journey, name)

      Agent.update(ctx.walk, fn state ->
        state
        |> Map.merge(more)
        |> Map.merge(%{conn: carry(session), kept: ctx.stage, slides: slides})
      end)

      session
    end

    # A LiveView or static page lives in the stage's process: carry its conn
    # (the cookies) and path, and reopen it in the next stage.
    defp carry(%PhoenixTest.Live{conn: conn} = s), do: {:reopen, conn, s.current_path}
    defp carry(%PhoenixTest.Static{conn: conn} = s), do: {:reopen, conn, s.current_path}
    defp carry(session), do: session

    # A page rendered by a POST has no address to reopen: the next stage starts from the cookies.
    defp reopen({:reopen, conn, path}, router) do
      if Phoenix.Router.route_info(router, "GET", URI.parse(path).path, "") == :error,
        do: conn,
        else: PhoenixTest.visit(conn, path)
    end

    defp reopen(session, _router), do: session

    # Starts no sandbox owner for this module: the endpoint uses the real pool.
    defp hold_off_sandbox(otp_app) do
      previous = Application.fetch_env(otp_app, :ecto_repos)
      Application.put_env(otp_app, :ecto_repos, [])
      ExUnit.Callbacks.on_exit(fn -> restore(otp_app, :ecto_repos, previous) end)
    end

    defp restore(app, key, {:ok, value}), do: Application.put_env(app, key, value)
    defp restore(app, key, :error), do: Application.delete_env(app, key)
  end
end
