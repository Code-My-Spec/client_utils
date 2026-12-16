defmodule Mix.Tasks.ClientUtils.HostingTest do
  @moduledoc """
  customer-repo-installer: `mix client_utils.hosting.install` into a fresh
  `mix phx.new` app (Igniter's phx_test_project runs phx_new's generator),
  and `mix client_utils.hosting.upgrade` over it.
  """
  use ExUnit.Case, async: true

  import Igniter.Test

  @callers ~w(provision-environment deploy backup restore)
           |> Enum.map(&".github/workflows/#{&1}.yml")

  @created @callers ++
             [
               "Dockerfile",
               "config/deploy.yml",
               "config/deploy.uat.yml",
               "config/deploy.prod.yml",
               ".kamal/secrets",
               ".kamal/secrets-common",
               "lib/test_web/controllers/health_controller.ex",
               "rel/overlays/bin/server",
               "rel/overlays/bin/migrate",
               "lib/test/release.ex"
             ]

  @updated ["lib/test_web/router.ex", "config/runtime.exs", "config/prod.exs"]

  defp install(igniter \\ phx_test_project(), argv \\ []),
    do: Igniter.compose_task(igniter, "client_utils.hosting.install", argv)

  defp changed(igniter) do
    igniter.rewrite
    |> Rewrite.sources()
    |> Enum.filter(&Igniter.changed?/1)
    |> Enum.map(& &1.path)
    |> Enum.sort()
  end

  defp content(igniter, path),
    do: igniter.rewrite |> Rewrite.source!(path) |> Rewrite.Source.get(:content)

  test "customer-repo-installer: criterion 1 installing into a fresh phx.new app writes exactly the listed files" do
    igniter = install()

    assert changed(igniter) == Enum.sort(@created ++ @updated)
    for path <- @created, do: assert_creates(igniter, path)

    for path <- @callers do
      assert content(igniter, path) =~
               ~r{uses: Code-My-Spec/hosted-workflows/\.github/workflows/[a-z-]+\.yml@workflows-v1$}m
    end

    assert content(igniter, "config/deploy.uat.yml") =~ "APP_ENV: uat"
    assert content(igniter, "config/deploy.yml") =~ ~r/^service: test$/m
    assert content(igniter, "config/deploy.yml") =~ ~s(ENV["GITHUB_REPOSITORY"]&.downcase)
    assert content(igniter, "Dockerfile") =~ "/app/_build/${MIX_ENV}/rel/test ./"
    assert content(igniter, "Dockerfile") =~ ~r/^ARG ELIXIR_VERSION=\d+\.\d+\.\d+$/m
    assert content(igniter, "config/deploy.prod.yml") =~ "path: /health"
    assert content(igniter, ".kamal/secrets") =~ "bao kv get"
    # The test project has no deps, so its formatter may add the parens Phoenix's drops.
    assert content(igniter, "lib/test_web/router.ex") =~
             ~r{get[( ]"/health", HealthController, :index}

    # The proxy's http check must not be redirected by force_ssl.
    assert content(igniter, "config/prod.exs") =~ ~r|^\s+paths: \["/health"\],$|m
    assert content(igniter, "rel/overlays/bin/server") =~ "CMS_GIVEN_DATABASE_URL"
    assert content(igniter, "config/runtime.exs") =~ "http://cms-otel-collector:4318"

    assert_has_task(igniter, "client_utils.hosting.chmod", [
      "rel/overlays/bin/server",
      "rel/overlays/bin/migrate"
    ])
  end

  test "hosted-dev-logs-reach-telemetry-2: criterion 1 the installed dev destination exports to the collector and tags provisioning wrote" do
    igniter = install(phx_test_project(), ["--environments", "dev,uat"])
    dev = content(igniter, "config/deploy.dev.yml")

    assert dev =~
             ~s|OTEL_EXPORTER_OTLP_ENDPOINT: <%= ENV.fetch("OTEL_EXPORTER_OTLP_ENDPOINT") %>|

    assert dev =~ ~s|OTEL_RESOURCE_ATTRIBUTES: <%= ENV.fetch("OTEL_RESOURCE_ATTRIBUTES") %>|
    refute dev =~ "cms-otel-collector"

    assert content(igniter, "config/deploy.uat.yml") =~
             ~s(OTEL_EXPORTER_OTLP_ENDPOINT: <%= ENV["OTEL_EXPORTER_OTLP_ENDPOINT"] || "http://cms-otel-collector:4318" %>)
  end

  test "customer-repo-installer: criterion 2 a second install run changes nothing" do
    installed = install() |> apply_igniter!()

    again = install(installed)

    assert_unchanged(again)
    assert again.tasks == []
  end

  test "customer-repo-installer: criterion 3 the upgrader moves a caller pin from workflows-v1 to workflows-v2" do
    installed = install() |> apply_igniter!()

    upgraded =
      Igniter.compose_task(installed, "client_utils.hosting.upgrade", ["--pin", "workflows-v2"])

    deploy = content(upgraded, ".github/workflows/deploy.yml")
    assert deploy =~ "deploy.yml@workflows-v2"
    refute deploy =~ "workflows-v1"

    # Only the callers' pins moved; nothing the app owns was touched.
    assert changed(upgraded) == Enum.sort(@callers)
  end

  test "hosted-dev-rails-end-before-dns-2: criterion 4 the installer gives the repo .kamal/secrets-common, which names what a destination deploy resolves" do
    secrets = content(install(), ".kamal/secrets-common")

    for name <- ~w(KAMAL_REGISTRY_USERNAME KAMAL_REGISTRY_PASSWORD SECRET_KEY_BASE DATABASE_URL) do
      assert secrets =~ ~r/^#{name}=\$#{name}$/m, ".kamal/secrets-common does not source #{name}"
    end

    refute secrets =~ "bao"
  end

  test "hosted-dev-rails-end-before-dns-2: criterion 3 and 5 the dev destination drops the base config's network and declares no postgres accessory" do
    igniter = install(phx_test_project(), ["--environments", "dev,uat"])
    dev = content(igniter, "config/deploy.dev.yml")

    # Kamal refuses `options: null` and its merge keeps a base network, so
    # neither the dev destination nor the base config names one.
    refute dev =~ ~r/^\s*options:/m
    refute content(igniter, "config/deploy.yml") =~ ~r/^\s*(options|network):/m
    refute dev =~ "network:"
    refute kamal_reads(dev, []) =~ ~r/^accessories:/m

    # uat on one of our servers deploys as dev does: the box's Docker attaches
    # a container to one network, kamal's own.
    uat = content(igniter, "config/deploy.uat.yml")
    refute uat =~ ~r/^\s*options:/m
    refute uat =~ "network:"
  end

  test "an app that has its own Dockerfile and base config keeps them" do
    igniter =
      phx_test_project()
      |> Igniter.create_new_file("Dockerfile", "FROM mine\n")
      |> Igniter.create_new_file("config/deploy.yml", "service: mine\n")
      |> install()

    assert content(igniter, "Dockerfile") == "FROM mine\n"
    assert content(igniter, "config/deploy.yml") == "service: mine\n"
  end

  test "the upgrader rewrites an owned file and leaves the app's own" do
    installed =
      install()
      |> apply_igniter!()
      |> Igniter.update_file(".kamal/secrets", &Rewrite.Source.update(&1, :content, "X=1\n"))
      |> Igniter.update_file(
        "config/deploy.uat.yml",
        &Rewrite.Source.update(&1, :content, "servers: {}\n")
      )
      |> apply_igniter!()

    upgraded = Igniter.compose_task(installed, "client_utils.hosting.upgrade", [])

    assert changed(upgraded) == [".kamal/secrets"]
    assert content(upgraded, ".kamal/secrets") =~ "bao kv get"
    assert content(upgraded, "config/deploy.uat.yml") == "servers: {}\n"
  end

  @tag :tmp_dir
  test "the callers task writes the four callers at this version's pin, with no igniter involved",
       %{tmp_dir: dir} do
    Mix.Tasks.ClientUtils.Hosting.Callers.run([dir])

    assert dir |> File.ls!() |> Enum.sort() ==
             ~w(backup.yml deploy.yml provision-environment.yml restore.yml)

    for name <- ClientUtils.Hosting.callers() do
      assert File.read!(Path.join(dir, "#{name}.yml")) =~
               "uses: Code-My-Spec/hosted-workflows/.github/workflows/#{name}.yml@#{ClientUtils.Hosting.pin()}\n"
    end
  end

  @tag :tmp_dir
  test "the chmod task makes the scripts it is given executable and skips a missing one",
       %{tmp_dir: dir} do
    script = Path.join(dir, "server")
    File.write!(script, "#!/bin/sh\n")

    Mix.Tasks.ClientUtils.Hosting.Chmod.run([script, Path.join(dir, "absent")])

    assert Bitwise.band(File.stat!(script).mode, 0o111) == 0o111
  end

  test "the health controller the installer writes aliases Ecto.Adapters.SQL, as credo --strict asks" do
    controller = content(install(), "lib/test_web/controllers/health_controller.ex")
    # The commit Kamal deployed, which CodeMySpec shows for the environment.
    assert controller =~ ~s|commit: System.get_env("KAMAL_VERSION")|

    assert controller =~ "alias Ecto.Adapters.SQL\n"
    assert controller =~ "SQL.query(Test.Repo,"
  end

  test "a health controller Igniter keeps elsewhere is rewritten where it is, not written again beside it" do
    elsewhere = "lib/test_web/health_controller.ex"

    installed =
      phx_test_project()
      |> Igniter.create_new_file(elsewhere, "defmodule TestWeb.HealthController do\nend\n")
      |> install()

    assert content(installed, elsewhere) =~ "SQL.query(Test.Repo,"
    refute "lib/test_web/controllers/health_controller.ex" in changed(installed)
  end

  test "an existing health route with another action is pointed at index, the one action the controller has" do
    router = "lib/test_web/router.ex"

    installed =
      phx_test_project()
      |> Igniter.update_file(router, fn source ->
        Rewrite.Source.update(source, :content, fn content ->
          String.replace(
            content,
            ~s|get "/", PageController, :home|,
            ~s|get "/", PageController, :home\n    get "/health", HealthController, :show|
          )
        end)
      end)
      |> apply_igniter!()
      |> install()

    assert content(installed, router) =~ ~s|get "/health", HealthController, :index|
    refute content(installed, router) =~ "HealthController, :show"
  end

  test "an app with assets/package.json gets a Dockerfile that installs its npm packages before the assets build" do
    with_npm =
      phx_test_project()
      |> Igniter.create_new_file(
        "assets/package.json",
        ~s({"dependencies": {"html-to-image": "1.11.11"}})
      )
      |> install()
      |> content("Dockerfile")

    assert with_npm =~ "build-essential git curl nodejs npm"
    [_before, after_install] = String.split(with_npm, "npm ci --prefix assets", parts: 2)
    assert after_install =~ "mix assets.deploy"

    without = content(install(), "Dockerfile")
    refute without =~ "npm"
  end

  test "the base config names ghcr.io where the environment's file names no registry" do
    base = content(install(), "config/deploy.yml")

    assert kamal_reads(base, [{"KAMAL_REGISTRY_USERNAME", "u"}]) =~
             ~r/^registry:\n  server: ghcr\.io$/m

    assert kamal_reads(base, [
             {"KAMAL_REGISTRY_USERNAME", "u"},
             {"CMS_REGISTRY_SERVER", "10.1.0.2:5000"}
           ]) =~
             "server: 10.1.0.2:5000"
  end

  test "own-repo: a repo holding its own copies of the reusable workflows gets callers that call them" do
    sent =
      phx_test_project()
      |> Igniter.create_new_file(".github/workflows/codemyspec-deploy.yml", "name: deploy\n")
      |> apply_igniter!()

    installed = install(sent)

    for name <- ~w(provision-environment deploy backup restore) do
      caller = content(installed, ".github/workflows/#{name}.yml")
      assert caller =~ "uses: ./.github/workflows/codemyspec-#{name}.yml"
      refute caller =~ "Code-My-Spec/hosted-workflows/.github"
    end
  end

  test "own-server: on the engineer's own server a destination holds its own Postgres and names nothing of ours" do
    igniter = install(phx_test_project(), ["--environments", "dev,uat"])

    own = [
      {"CMS_OWN_SERVER", "1"},
      {"BOX_HOST", "root@203.0.113.9"},
      {"DEPLOY_HOST", "uat.shop.example"},
      {"POSTGRES_USER", "shop"},
      {"POSTGRES_DB", "shop_uat"}
    ]

    for env <- ~w(dev uat) do
      read = kamal_reads(content(igniter, "config/deploy.#{env}.yml"), own)

      # Kamal reaches the box by its address, whatever the hostname's DNS says.
      assert read =~ ~r/^    hosts:\n    - 203\.0\.113\.9$/m

      assert read =~
               ~r/^accessories:\n  postgres:\n    image: postgres:17\n    host: 203\.0\.113\.9$/m

      assert read =~ "POSTGRES_DB: shop_uat"
      assert read =~ ~r/^      secret:\n      - POSTGRES_PASSWORD$/m
      assert read =~ "OTEL_TRACES_EXPORTER: none"
      refute read =~ ~r/^\s*options:/m
      refute read =~ "db_net"
      refute read =~ "otel-collector"
      refute read =~ "OTEL_EXPORTER_OTLP_ENDPOINT"
    end
  end

  test "own-server: on a CodeMySpec server a destination has no accessory and takes its collector from the environment's file" do
    igniter = install(phx_test_project(), ["--environments", "dev,uat"])

    refute kamal_reads(content(igniter, "config/deploy.dev.yml"), []) =~ ~r/^accessories:/m

    uat = content(igniter, "config/deploy.uat.yml")
    bare = kamal_reads(uat, [{"DEPLOY_HOST", "uat.shop.codemyspec.com"}])
    refute bare =~ ~r/^accessories:/m
    refute bare =~ "network:"
    assert bare =~ "OTEL_EXPORTER_OTLP_ENDPOINT: http://cms-otel-collector:4318"

    assert kamal_reads(uat, []) =~ "OTEL_EXPORTER_OTLP_ENDPOINT: http://otel-collector:4318"
  end

  # The destination as Kamal reads it: ERB over the job's environment, then YAML.
  defp kamal_reads(destination, env) do
    path = Path.join(System.tmp_dir!(), "destination-#{System.unique_integer([:positive])}.yml")
    File.write!(path, destination)

    hosted = [
      {"CMS_OWN_SERVER", ""},
      {"DEPLOY_HOST", "uat.shop.codemyspec.com"},
      {"OTEL_EXPORTER_OTLP_ENDPOINT", "http://otel-collector:4318"},
      {"OTEL_RESOURCE_ATTRIBUTES", "a=b"}
    ]

    {out, 0} =
      System.cmd(
        "ruby",
        [
          "-rerb",
          "-ryaml",
          "-e",
          ~s|puts YAML.safe_load(ERB.new(File.read(ARGV[0])).result).to_yaml|,
          path
        ],
        env: if(env == [], do: hosted, else: env)
      )

    File.rm!(path)
    out
  end
end
