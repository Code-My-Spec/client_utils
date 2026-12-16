defmodule ClientUtils.Hosting do
  @moduledoc """
  CodeMySpec hosting's pieces of a Phoenix app.

  `mix client_utils.hosting.install` writes them; `mix client_utils.hosting.upgrade`
  bumps the workflow callers' pin and rewrites the files client_utils owns.

  client_utils owns the four workflow callers, `.kamal/secrets`,
  `.kamal/secrets-common` (what a destination deploy resolves its secrets
  from), the release scripts `rel/overlays/bin/server` and
  `rel/overlays/bin/migrate`, and the health controller. The rest the
  installer writes once and leaves to the app: the `Dockerfile`, Kamal's base
  config and its destinations, the `/health` route, the release module and
  the OTel config in runtime.exs.

  Nothing here needs Igniter; what does is in the two tasks.
  """

  # The tag of CodeMySpec's reusable workflows this version pins its callers
  # to, in the public Code-My-Spec/hosted-workflows, which a repo in any
  # organisation can call: code_my_spec's publish-workflows.yml copies the
  # workflows there and moves the tag.
  @pin "workflows-v1"

  # Our OTLP collector's usual name, for an environment whose file names none.
  @collector "http://cms-otel-collector:4318"

  @callers ~w(provision-environment deploy backup restore)

  # The Elixir and OTP a new Dockerfile builds with, and the date suffix of
  # the hexpm/elixir image for that pair: the same as cms_new's
  # Phx.New.Toolchain. The Dockerfile is the app's own once written.
  @toolchain [elixir: "1.20.5", otp: "29.1.2", image_date: "20261027"]

  @doc "The workflows-v<N> tag this version pins its callers to."
  def pin, do: @pin

  @doc "The OTLP endpoint every app exports to."
  def collector, do: @collector

  @doc "The toolchain a new Dockerfile builds with: `:elixir`, `:otp`, `:image_date`."
  def toolchain, do: @toolchain

  @doc "The names of the thin workflow callers."
  def callers, do: @callers

  @doc "The release scripts, which must be executable."
  def scripts, do: ["rel/overlays/bin/server", "rel/overlays/bin/migrate"]

  @doc """
  A caller's content, pinned to `pin`. With `:local` it calls the copy of the
  reusable workflow CodeMySpec sent to the repo itself, as a repo in the
  customer's own GitHub account has.
  """
  def caller(name, :local) when name in @callers do
    String.replace(
      caller(name, @pin),
      "uses: Code-My-Spec/hosted-workflows/.github/workflows/#{name}.yml@#{@pin}",
      "uses: ./#{local(name)}"
    )
  end

  def caller(name, pin) when name in @callers,
    do: render("callers/#{name}.yml", pin: pin)

  @doc "Where a repo in the customer's own GitHub holds its copy of reusable workflow `name`."
  def local(name), do: ".github/workflows/codemyspec-#{name}.yml"

  @doc "What `mix client_utils.hosting.<task>` says in an app with no igniter."
  def no_igniter(task) do
    """
    mix client_utils.hosting.#{task} is written with Igniter, which this app does not have. \
    Add it to deps in mix.exs:

        {:igniter, "~> 0.6", only: [:dev, :test]}

    then run:

        mix deps.get
        mix deps.compile client_utils --force
        mix client_utils.hosting.#{task}
    """
  end

  @doc "Renders the template at `path` under priv/templates/hosting with `assigns`."
  def render(path, assigns) do
    :client_utils
    |> Application.app_dir("priv/templates/hosting/#{path}.eex")
    |> EEx.eval_file(assigns: assigns)
  end
end
