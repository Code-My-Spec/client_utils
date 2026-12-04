# The installer where the project has igniter (an optional dependency), and a
# task that says how to get it where it has not. Each branch defines the
# module: Mix recompiles a dependency's file when igniter arrives only if the
# file defined one.
if Code.ensure_loaded?(Igniter) do
  defmodule Mix.Tasks.ClientUtils.Hosting.Install do
    use Igniter.Mix.Task

    alias ClientUtils.Hosting

    @example "mix client_utils.hosting.install --environments uat,prod"

    @shortdoc "Installs CodeMySpec hosting's pieces into a Phoenix app"
    @moduledoc """
    #{@shortdoc}

    Writes:

    - the thin callers `.github/workflows/{provision-environment,deploy,backup,restore}.yml`,
      pinned to this version's workflows-v<N> tag
    - a `Dockerfile` and Kamal's base `config/deploy.yml`, where the app has none
    - a Kamal destination `config/deploy.<env>.yml` for each environment
    - `.kamal/secrets`, reading from OpenBao, and `.kamal/secrets-common`
    - the `/health` endpoint: its controller, its route, and its exclusion from
      `force_ssl` in `config/prod.exs`
    - the release scripts `rel/overlays/bin/{server,migrate}` and the release module
    - the OTel exporter config in `config/runtime.exs`, pointing at our collector

    A second run changes nothing. Needs `igniter` among the app's dependencies.

    ## Example

    ```bash
    #{@example}
    ```

    ## Options

    * `--environments` - the Kamal destinations to write (default `uat,prod`)
    """

    @environments ["uat", "prod"]

    @impl Igniter.Mix.Task
    def info(_argv, _composing_task) do
      %Igniter.Mix.Task.Info{
        group: :client_utils,
        example: @example,
        schema: [environments: :csv]
      }
    end

    @impl Igniter.Mix.Task
    def igniter(igniter) do
      environments =
        case igniter.args.options[:environments] do
          empty when empty in [nil, []] -> @environments
          environments -> environments
        end

      assigns = assigns(igniter)

      igniter
      |> owned(Hosting.pin())
      |> base(assigns)
      |> destinations(environments, assigns)
      |> release_file(assigns)
      |> health_route()
      |> health_past_force_ssl()
      |> otel()
    end

    @doc """
    Writes every file client_utils owns, pinned to `pin`, replacing what is
    there and leaving an equal file unchanged. The upgrader is this alone.
    """
    def owned(igniter, pin) do
      assigns = assigns(igniter, pin: pin)

      # A repo holding its own copies keeps calling them.
      pin = if Igniter.exists?(igniter, Hosting.local("deploy")), do: :local, else: pin
      {igniter, health_controller} = health_controller_path(igniter)

      files =
        Enum.map(Hosting.callers(), &{".github/workflows/#{&1}.yml", Hosting.caller(&1, pin)}) ++
          [
            {".kamal/secrets", Hosting.render("kamal/secrets", assigns)},
            {".kamal/secrets-common", Hosting.render("kamal/secrets-common", assigns)},
            {"rel/overlays/bin/server", Hosting.render("bin/server", assigns)},
            {"rel/overlays/bin/migrate", Hosting.render("bin/migrate", assigns)},
            {health_controller, Hosting.render("health_controller.ex", assigns)}
          ]

      igniter =
        Enum.reduce(files, igniter, fn {path, content}, igniter ->
          Igniter.create_or_update_file(igniter, path, content, fn source ->
            Rewrite.Source.update(source, :content, content)
          end)
        end)

      if Igniter.changed?(igniter, Hosting.scripts()) do
        Igniter.add_task(igniter, "client_utils.hosting.chmod", Hosting.scripts())
      else
        igniter
      end
    end

    # The file the health controller is in, or where Igniter keeps a module of
    # its name: Igniter moves a new module there, so a path of our own choosing
    # would be written again, beside the moved one, by the next run.
    defp health_controller_path(igniter) do
      module = Module.concat(Igniter.Libs.Phoenix.web_module(igniter), HealthController)

      case Igniter.Project.Module.find_module(igniter, module) do
        {:ok, {igniter, source, _zipper}} -> {igniter, source.path}
        {:error, igniter} -> {igniter, Igniter.Project.Module.proper_location(igniter, module)}
      end
    end

    # The names the templates are rendered with, plus `extra`.
    defp assigns(igniter, extra \\ []) do
      [
        app: Igniter.Project.Application.app_name(igniter),
        web: inspect(Igniter.Libs.Phoenix.web_module(igniter)),
        repo: inspect(Igniter.Project.Module.module_name(igniter, "Repo")),
        release: inspect(release_module(igniter)),
        collector: Hosting.collector()
      ] ++ extra
    end

    # The app's release module, which bin/migrate calls.
    defp release_module(igniter), do: Igniter.Project.Module.module_name(igniter, "Release")

    # The image and Kamal's base config, for an app that has neither (one not
    # made by cms_new). The app's own once written.
    defp base(igniter, assigns) do
      igniter
      |> Igniter.create_new_file(
        "Dockerfile",
        Hosting.render(
          "docker/Dockerfile",
          Hosting.toolchain() ++ [npm: Igniter.exists?(igniter, "assets/package.json")] ++ assigns
        ),
        on_exists: :skip
      )
      |> Igniter.create_new_file("config/deploy.yml", Hosting.render("kamal/deploy.yml", assigns),
        on_exists: :skip
      )
    end

    # The app's own once written: an existing destination is left as it is.
    defp destinations(igniter, environments, assigns) do
      Enum.reduce(environments, igniter, fn env, igniter ->
        content = Hosting.render("kamal/deploy.env.yml", [env: env] ++ assigns)
        Igniter.create_new_file(igniter, "config/deploy.#{env}.yml", content, on_exists: :skip)
      end)
    end

    defp release_file(igniter, assigns) do
      module = release_module(igniter)

      case Igniter.Project.Module.module_exists(igniter, module) do
        {true, igniter} ->
          igniter

        {false, igniter} ->
          Igniter.create_new_file(
            igniter,
            Igniter.Project.Module.proper_location(igniter, module),
            Hosting.render("release.ex", assigns),
            on_exists: :skip
          )
      end
    end

    defp health_route(igniter) do
      {igniter, router} = Igniter.Libs.Phoenix.select_router(igniter)
      web = Igniter.Libs.Phoenix.web_module(igniter)

      case router && Igniter.Project.Module.find_module(igniter, router) do
        {:ok, {igniter, source, _zipper}} ->
          content = Rewrite.Source.get(source, :content)

          if content =~ "HealthController" do
            # The controller client_utils writes answers index/2 only.
            Igniter.update_file(igniter, Rewrite.Source.get(source, :path), fn source ->
              Rewrite.Source.update(
                source,
                :content,
                String.replace(content, ~r/(HealthController,\s*):\w+/, "\\1:index")
              )
            end)
          else
            Igniter.Libs.Phoenix.add_scope(
              igniter,
              "/",
              ~s|get "/health", HealthController, :index|,
              router: router,
              arg2: web
            )
          end

        _ ->
          Igniter.add_warning(igniter, """
          No router found: add the health route yourself:

              get "/health", HealthController, :index
          """)
      end
    end

    # kamal-proxy's check is plain http, and force_ssl answers it with a 301,
    # which the proxy reads as an unhealthy container. phx.new's prod.exs
    # carries the exclusion commented out: this turns it on.
    @stock_exclusion ~s|# paths: ["/health"],|

    defp health_past_force_ssl(igniter) do
      path = "config/prod.exs"

      if Igniter.exists?(igniter, path) do
        Igniter.update_file(igniter, path, fn source ->
          content = Rewrite.Source.get(source, :content)

          cond do
            content =~ @stock_exclusion ->
              Rewrite.Source.update(
                source,
                :content,
                String.replace(content, @stock_exclusion, ~s|paths: ["/health"],|)
              )

            content =~ "force_ssl" and not (content =~ ~s|"/health"|) ->
              {:warning,
               """
               #{path} sets force_ssl without excluding the health path. Add it,
               or the proxy's http check is redirected and no deploy turns healthy:

                   force_ssl: [exclude: [paths: ["/health"], hosts: ["localhost", "127.0.0.1"]]]
               """}

            true ->
              source
          end
        end)
      else
        igniter
      end
    end

    defp otel(igniter) do
      endpoint =
        Sourceror.parse_string!(
          ~s|System.get_env("OTEL_EXPORTER_OTLP_ENDPOINT", #{inspect(Hosting.collector())})|
        )

      igniter
      |> Igniter.Project.Config.configure_runtime_env(
        :prod,
        :opentelemetry,
        [:traces_exporter],
        :otlp
      )
      |> Igniter.Project.Config.configure_runtime_env(
        :prod,
        :opentelemetry_exporter,
        [:otlp_protocol],
        :http_protobuf
      )
      |> Igniter.Project.Config.configure_runtime_env(
        :prod,
        :opentelemetry_exporter,
        [:otlp_endpoint],
        {:code, endpoint}
      )
    end
  end
else
  defmodule Mix.Tasks.ClientUtils.Hosting.Install do
    @shortdoc "Installs CodeMySpec hosting's pieces into a Phoenix app (needs igniter)"

    @moduledoc """
    #{@shortdoc}

    This app has no `igniter`, which the installer is written with. Add it and
    run the task again:

        {:igniter, "~> 0.6", only: [:dev, :test]}
    """

    use Mix.Task

    @impl true
    def run(_argv), do: Mix.raise(ClientUtils.Hosting.no_igniter("install"))
  end
end
