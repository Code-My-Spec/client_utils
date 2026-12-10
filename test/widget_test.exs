defmodule ClientUtils.WidgetTest do
  use ExUnit.Case, async: false
  alias ClientUtils.{SupportWidgetLive, Widget, WidgetVerifyController}

  test "widget supervision starts only with a URL and credential path" do
    app = :widget_startup_test

    on_exit(fn ->
      Application.delete_env(app, :codemyspec_server_url)
      Application.delete_env(app, :codemyspec_credentials_path)
    end)

    assert :ignore = Widget.start_link(otp_app: app)
    Application.put_env(app, :codemyspec_server_url, "https://example.com")
    assert :ignore = Widget.start_link(otp_app: app)
    Application.put_env(app, :codemyspec_credentials_path, "/private/widget.json")
    assert Widget.configured?(app)
    assert is_pid(start_supervised!({Widget, otp_app: app}))
  end

  test "anonymous mounts without a session identifier never share an identity" do
    socket = %Phoenix.LiveView.Socket{assigns: %{__changed__: %{}}}
    {:ok, first, _} = SupportWidgetLive.mount(%{}, %{}, socket)
    {:ok, second, _} = SupportWidgetLive.mount(%{}, %{}, socket)
    refute first.assigns.identity.id == second.assigns.identity.id
  end

  test "browser parameters do not replace the authenticated host identity" do
    socket = %Phoenix.LiveView.Socket{
      assigns: %{__changed__: %{}, current_scope: %{user: %{id: 1, email: "real@example.com"}}}
    }

    {:ok, mounted, _} =
      SupportWidgetLive.mount(
        %{"user_id" => "victim", "user_email" => "victim@example.com"},
        %{},
        socket
      )

    assert mounted.assigns.identity == %{id: "1", email: "real@example.com"}
  end

  test "missing configuration degrades gracefully and never authenticates verification" do
    assert :ignore = Widget.start_link(otp_app: :widget_unconfigured_test)
    refute Process.whereis(ClientUtils.WidgetSupervisor)
    assert {:error, :not_configured} = Widget.ensure_started("one", "one@example.com")
    conn = Plug.Test.conn(:post, "/_cms/verify/widget") |> WidgetVerifyController.create(%{})
    assert conn.status == 401
  end

  describe "a client and the widgets that are open" do
    setup do
      app = :widget_idle_test
      Application.put_env(app, :codemyspec_server_url, "http://127.0.0.1:1")
      Application.put_env(app, :codemyspec_credentials_path, "/nonexistent/widget.json")
      Application.put_env(:client_utils, :widget_idle_ms, 30)

      on_exit(fn ->
        Application.delete_env(app, :codemyspec_server_url)
        Application.delete_env(app, :codemyspec_credentials_path)
        Application.delete_env(:client_utils, :widget_idle_ms)
      end)

      start_supervised!({Widget, otp_app: app})
      :ok
    end

    test "the client stops once its last viewer is gone, and is not started again" do
      test = self()

      viewer =
        spawn(fn ->
          send(test, Widget.ensure_started("ana", "ana@example.com"))
          receive(do: (:leave -> :ok))
        end)

      assert_receive {:ok, client}
      ref = Process.monitor(client)

      # Open on a screen: it outlives the idle time.
      refute_receive {:DOWN, ^ref, :process, _pid, _reason}, 100

      send(viewer, :leave)
      assert_receive {:DOWN, ^ref, :process, _pid, :normal}, 1_000
      assert Registry.lookup(ClientUtils.WidgetRegistry, "ana") == []
      assert DynamicSupervisor.which_children(ClientUtils.WidgetSupervisor) == []
    end

    test "a second widget keeps the client the first one started" do
      test = self()

      first =
        spawn(fn ->
          send(test, Widget.ensure_started("ben", "ben@example.com"))
          receive(do: (:leave -> :ok))
        end)

      assert_receive {:ok, client}
      assert {:ok, ^client} = Widget.ensure_started("ben", "ben@example.com")
      ref = Process.monitor(client)

      send(first, :leave)
      refute_receive {:DOWN, ^ref, :process, _pid, _reason}, 150
    end
  end
end
