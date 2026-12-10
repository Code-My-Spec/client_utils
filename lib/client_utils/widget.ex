defmodule ClientUtils.Widget do
  @moduledoc """
  Public interface to a user's support `WidgetClient`. Starts one Slipstream
  client per user on demand (under the app's DynamicSupervisor, keyed in the
  Registry) and exposes chat send / pagination / feedback / state to
  `SupportWidgetLive`. Shared by applications through `client_utils`.
  """

  alias ClientUtils.WidgetClient

  @doc "Start the widget's registry, clients and local message bus under your supervision tree."
  def child_spec(opts) do
    %{id: __MODULE__, start: {__MODULE__, :start_link, [opts]}, type: :supervisor}
  end

  @doc "Start the widget supervisor. Connection credentials are read from this OTP application's config."
  def start_link(opts) do
    app = Keyword.fetch!(opts, :otp_app)

    if configured?(app), do: start_configured(app), else: :ignore
  end

  @doc "Whether both the backend server URL and private credential path are configured."
  def configured?(app) do
    Enum.all?([:codemyspec_server_url, :codemyspec_credentials_path], fn key ->
      value = Application.get_env(app, key)
      is_binary(value) and String.trim(value) != ""
    end)
  end

  defp start_configured(app) do
    children = [
      {Registry, keys: :unique, name: ClientUtils.WidgetRegistry, meta: [otp_app: app]},
      {Phoenix.PubSub, name: ClientUtils.WidgetPubSub},
      {DynamicSupervisor, strategy: :one_for_one, name: ClientUtils.WidgetSupervisor}
    ]

    Supervisor.start_link(children, strategy: :one_for_all, name: ClientUtils.Widget)
  end

  @doc "Read host configuration without baking a generated application's name into the library."
  def config(key) do
    {:ok, app} = Registry.meta(ClientUtils.WidgetRegistry, :otp_app)
    Application.get_env(app, key)
  end

  @doc "The host's shared CodeMySpec client, also usable independently of the widget."
  def client do
    {:ok, app} = Registry.meta(ClientUtils.WidgetRegistry, :otp_app)
    ClientUtils.CodeMySpecClient.new(app)
  end

  def socket_url do
    case client().server_url do
      url when is_binary(url) ->
        uri = URI.parse(url)

        URI.to_string(%{
          uri
          | scheme: if(uri.scheme == "https", do: "wss", else: "ws"),
            path: "/widget"
        })

      _ ->
        nil
    end
  end

  @registry ClientUtils.WidgetRegistry
  @supervisor ClientUtils.WidgetSupervisor

  # The identity `verify/3` speaks as, kept apart from real visitors' threads.
  @verify_user "cms-verify"
  @verify_email "cms-verify@verify.invalid"

  @doc "Registry `:via` tuple for a user's client process."
  def via(user_id), do: {:via, Registry, {@registry, to_string(user_id)}}

  @doc "PubSub topic SupportWidgetLive subscribes to for a user's message updates."
  def topic(user_id), do: "codemyspec:widget:#{user_id}"

  @doc """
  Starts the user's client if not already running. Idempotent.

  The calling process is the client's viewer. A client stops a minute after
  its last viewer has gone (`:widget_idle_ms` of `:client_utils`), so a
  visitor who has left holds no connection to CodeMySpec.

  A client already running with a *different* origin is replaced rather than
  reused. `origin` is what tells CodeMySpec which site a message came from, and
  it is sent once, when the socket connects — so a client started earlier
  without one goes on reporting nothing forever, and `{:already_started, pid}`
  quietly discarded the origin the caller had just supplied.

  That is how a widget that was installed, connected and delivering messages
  still could not be proven: the messages arrived with no origin, so nothing
  could attribute them to the site that sent them.
  """
  def ensure_started(user_id, user_email, origin \\ nil) do
    if Process.whereis(@supervisor),
      do: user_id |> start_client(user_email, origin) |> viewed_by(self()),
      else: {:error, :not_configured}
  end

  # The caller is a viewer: the client stops soon after its last one is gone.
  defp viewed_by({:ok, pid} = started, viewer) do
    GenServer.cast(pid, {:viewer, viewer})
    started
  end

  defp viewed_by(other, _viewer), do: other

  defp start_client(user_id, user_email, origin) do
    spec =
      {WidgetClient, [user_id: to_string(user_id), user_email: user_email, origin: origin]}

    case DynamicSupervisor.start_child(@supervisor, spec) do
      {:ok, pid} ->
        {:ok, pid}

      {:error, {:already_started, pid}} ->
        restart_if_origin_changed(pid, spec, origin)

      :ignore ->
        {:error, :not_configured}

      other ->
        other
    end
  end

  defp restart_if_origin_changed(pid, spec, origin) do
    if origin in [nil, running_origin(pid)] do
      {:ok, pid}
    else
      DynamicSupervisor.terminate_child(@supervisor, pid)

      case DynamicSupervisor.start_child(@supervisor, spec) do
        {:ok, new_pid} -> {:ok, new_pid}
        {:error, {:already_started, existing}} -> {:ok, existing}
        other -> other
      end
    end
  end

  # A client that cannot answer is one being replaced anyway, so an unreadable
  # origin reads as "different" rather than raising.
  defp running_origin(pid) do
    case GenServer.call(pid, :origin, 2_000) do
      origin when is_binary(origin) -> origin
      _ -> nil
    end
  catch
    :exit, _ -> nil
  end

  @doc "Current accumulated messages for the user (for a freshly-mounted widget)."
  def state(user_id) do
    GenServer.call(via(user_id), :state)
  catch
    # No client running is not "fine, no messages" — it is the widget being
    # unavailable, and the widget has to be able to say so.
    :exit, _ -> %{messages: [], connected: false}
  end

  @doc """
  Sends `body` through the widget as its own check user and waits until
  CodeMySpec has stored it. Backs `POST /_cms/verify/widget`.

  `origin` is where the caller reached this app; CodeMySpec only counts the
  message as coming from the deployed site when it matches.
  """
  def verify(body, origin, timeout \\ 10_000) do
    with {:ok, pid} <- ensure_started(@verify_user, @verify_email, origin) do
      GenServer.call(pid, {:send_confirmed, body}, timeout)
    end
  catch
    :exit, {reason, _call} -> {:error, reason}
  end

  def send_message(user_id, body, attachments \\ []),
    do: cast(user_id, {:send_message, body, attachments})

  def load_older(user_id, before), do: cast(user_id, {:load_older, before})

  @doc """
  Ask CodeMySpec for a presigned S3 URL to upload a screenshot to. A `size` in
  bytes is signed into the URL, so S3 takes no larger body.
  """
  def request_screenshot_upload(user_id, content_type, size \\ nil),
    do: cast(user_id, {:request_screenshot_upload, content_type, size})

  @doc "Ask CodeMySpec for a presigned S3 URL to upload a chat attachment to; `size` as above."
  def request_chat_upload(user_id, content_type, filename, size \\ nil),
    do: cast(user_id, {:request_chat_upload, content_type, filename, size})

  @doc "Report a problem (title/description/severity) — filed as a CodeMySpec issue."
  def submit_feedback(user_id, payload), do: cast(user_id, {:submit_feedback, payload})

  defp cast(user_id, message) do
    GenServer.cast(via(user_id), message)
  catch
    :exit, _ -> :ok
  end
end
