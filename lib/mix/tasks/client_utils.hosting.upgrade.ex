# The upgrader where the project has igniter (an optional dependency), and a
# task that says how to get it where it has not (see the installer).
if Code.ensure_loaded?(Igniter) do
  defmodule Mix.Tasks.ClientUtils.Hosting.Upgrade do
    use Igniter.Mix.Task

    alias ClientUtils.Hosting
    alias Mix.Tasks.ClientUtils.Hosting.Install

    @example "mix client_utils.hosting.upgrade"

    @shortdoc "Bumps the hosting workflow callers' pin and rewrites the files client_utils owns"
    @moduledoc """
    #{@shortdoc}

    Rewrites the callers at this version's workflows-v<N> tag (or `--pin`), and
    `.kamal/secrets`, `.kamal/secrets-common`, the release scripts and the
    health controller from this version's templates. Nothing else in the app is
    touched: the Kamal destinations, the router, the release module and
    runtime.exs are the app's.

    Run it after `mix deps.update client_utils`. Needs `igniter` among the
    app's dependencies.

    ## Example

    ```bash
    #{@example}
    ```

    ## Options

    * `--pin` - the workflows-v<N> tag to pin the callers to (default: this version's)
    """

    @impl Igniter.Mix.Task
    def info(_argv, _composing_task) do
      %Igniter.Mix.Task.Info{
        group: :client_utils,
        example: @example,
        schema: [pin: :string]
      }
    end

    @impl Igniter.Mix.Task
    def igniter(igniter) do
      pin = igniter.args.options[:pin] || Hosting.pin()

      if pin =~ ~r/\Aworkflows-v\d+\z/ do
        Install.owned(igniter, pin)
      else
        Igniter.add_issue(igniter, "--pin must be a workflows-v<N> tag, not #{inspect(pin)}")
      end
    end
  end
else
  defmodule Mix.Tasks.ClientUtils.Hosting.Upgrade do
    @shortdoc "Rewrites the files client_utils' hosting installer owns (needs igniter)"

    @moduledoc """
    #{@shortdoc}

    This app has no `igniter`, which the upgrader is written with. Add it and
    run the task again:

        {:igniter, "~> 0.6", only: [:dev, :test]}
    """

    use Mix.Task

    @impl true
    def run(_argv), do: Mix.raise(ClientUtils.Hosting.no_igniter("upgrade"))
  end
end
