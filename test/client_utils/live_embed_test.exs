defmodule ClientUtils.LiveEmbedTest do
  use ExUnit.Case, async: false

  import Plug.Conn
  import Plug.Test

  alias ClientUtils.LiveEmbed

  @seed String.duplicate("s", 32)

  defmodule Page do
    @moduledoc false
    use Phoenix.LiveView, layout: false
    def mount(_params, session, socket), do: {:ok, assign(socket, who: session["who"])}
    def render(assigns), do: ~H|<h1>Hello {@who}</h1><img src="/dot.svg" />|
  end

  defmodule Layout do
    @moduledoc false
    use Phoenix.Component

    def root(assigns) do
      ~H"""
      <!DOCTYPE html>
      <html>
        <head>
          <link rel="stylesheet" href="/assets/app.css" />
          <script defer src="/assets/app.js">
          </script>
        </head>
        <body>{@inner_content}</body>
      </html>
      """
    end
  end

  defmodule Accounts do
    @moduledoc false
    def get_user_by_email("grace@example.com"), do: :grace
    def get_user_by_email(_email), do: nil
    def generate_user_session_token(:grace), do: "Grace"
  end

  defmodule Away do
    @moduledoc false
    use Phoenix.Controller, formats: []
    def go(conn, _params), do: redirect(conn, to: "/log-in")
  end

  defmodule Router do
    @moduledoc false
    use Phoenix.Router
    import Phoenix.LiveView.Router

    pipeline :browser do
      plug(:fetch_session)
      plug(ClientUtils.LiveEmbed.SignIn, context: Accounts)
      plug(:who)
      plug(:put_root_layout, html: {Layout, :root})
    end

    def who(conn, _opts), do: put_session(conn, :who, get_session(conn, :user_token) || "Ada")

    scope "/" do
      pipe_through(:browser)
      live("/hi", Page)
      live("/there", Page)
      get("/away", Away, :go)
    end
  end

  defmodule Endpoint do
    @moduledoc false
    use Phoenix.Endpoint, otp_app: :live_embed_test
    @session [store: :cookie, key: "_embed_test", signing_salt: "x1234567", same_site: "Lax"]
    socket("/live", Phoenix.LiveView.Socket,
      websocket: [check_csrf: false, connect_info: [session: @session]]
    )

    plug(ClientUtils.LiveEmbed, otp_app: :live_embed_test)
    plug(:assets)
    plug(Plug.Session, @session)
    plug(Router)

    defp assets(%{request_path: "/assets/app.css"} = conn, _),
      do: file(conn, "text/css", "b{color:red}")

    defp assets(%{request_path: "/assets/app.js"} = conn, _),
      do: file(conn, "text/javascript", "go('</script>')")

    defp assets(%{request_path: "/dot.svg"} = conn, _), do: file(conn, "image/svg+xml", "<svg/>")
    defp assets(%{request_path: "/secret.txt"} = conn, _), do: file(conn, "text/plain", "hush")
    defp assets(conn, _), do: conn

    defp file(conn, type, body),
      do: conn |> put_resp_content_type(type) |> send_resp(200, body) |> halt()
  end

  setup do
    Application.put_env(:live_embed_test, :live_embed, LiveEmbed.public_key(@seed))

    Application.put_env(:live_embed_test, Endpoint,
      secret_key_base: String.duplicate("s", 64),
      live_view: [signing_salt: "abcdefgh"],
      check_origin: ["https://its-own.example"]
    )

    start_supervised!(Endpoint)
    :ok
  end

  # A token made `ago` seconds from now.
  defp signed(seed, ago) do
    said = :erlang.term_to_binary({"/hi", nil, System.system_time(:second) + ago})
    signature = :crypto.sign(:eddsa, :none, "cms live embed" <> said, [seed, :ed25519])
    Base.url_encode64(signature <> said, padding: false)
  end

  defp get(path), do: Endpoint.call(conn(:get, path), [])
  defp page(token), do: get("/_embed/page?" <> URI.encode_query(token: token))
  defp ticket(html), do: Regex.run(~r/"ticket":"([^"]+)"/, html) |> List.last()

  test "a page is one document: styles, images and app.js inline, and no cookie of its visitor's" do
    conn = page(LiveEmbed.token(@seed, "/hi"))
    assert conn.status == 200
    assert page(signed(@seed, -590)).status == 200
    assert get_resp_header(conn, "access-control-allow-origin") == ["*"]
    html = conn.resp_body

    assert html =~ "Hello Ada"
    assert html =~ "<style>b{color:red}</style>"
    assert html =~ ~s(<base href="http://www.example.com:80/hi">)
    assert html =~ "go('<\\/script>')"
    assert html =~ "data:image/svg+xml"
    refute html =~ "/assets/app"
    refute html =~ "_embed_test="
    assert get_resp_header(conn, "set-cookie") == []
  end

  test "behind a proxy, its socket is where the visitor is, not where the proxy's request came in" do
    query = URI.encode_query(token: LiveEmbed.token(@seed, "/hi"))

    html =
      %{conn(:get, "/_embed/page?" <> query) | host: "app.example", port: 4000}
      |> put_req_header("x-forwarded-proto", "https")
      |> Endpoint.call([])
      |> Map.fetch!(:resp_body)

    assert html =~ ~s("socket":"wss://app.example")
    assert html =~ ~s("page":"https://app.example/hi")
    refute html =~ ":4000"
  end

  test "its socket is taken with the ticket in place of the cookies, from a frame of no origin" do
    ticket = ticket(page(LiveEmbed.token(@seed, "/hi")).resp_body)

    connect = fn query ->
      :get
      |> conn("/_embed/live/websocket?" <> URI.encode_query(query))
      |> Map.update!(:req_headers, &[{"host", "app.example"} | &1])
      |> put_req_header("origin", "null")
      |> put_req_header("connection", "upgrade")
      |> put_req_header("upgrade", "websocket")
      |> put_req_header("sec-websocket-version", "13")
      |> put_req_header("sec-websocket-key", Base.encode64("0123456789abcdef"))
      |> Endpoint.call([])
    end

    connect.(ticket: ticket, vsn: "2.0.0")
    assert_received {_ref, :upgrade, {:websocket, state}}
    assert inspect(state, limit: :infinity) =~ ~s("who" => "Ada")

    assert connect.(ticket: "made-up", vsn: "2.0.0").status == 401
    refute_received {_ref, :upgrade, _}
  end

  test "a page follows edits only where the application reloads its code, and to who has the ticket" do
    html = page(LiveEmbed.token(@seed, "/hi")).resp_body
    assert html =~ ~s("reloads":false)
    assert get("/_embed/reload/websocket?" <> URI.encode_query(ticket: ticket(html))).status == 404
    assert get("/_embed/reload/websocket?ticket=made-up").status == 404
  end

  test "a page is seen as whoever the token names, and so is the page a link of it opens" do
    named = &page(LiveEmbed.token(@seed, &1, &2))
    html = named.("/hi", "grace@example.com").resp_body
    assert html =~ "Hello Grace"

    next = get("/_embed/page?" <> URI.encode_query(path: "/there", ticket: ticket(html)))
    assert next.status == 200 and next.resp_body =~ "Hello Grace"
    assert ticket(next.resp_body)

    nobody = named.("/hi", "nobody@example.com")
    assert nobody.status == 409 and nobody.resp_body =~ "Nobody here has the email nobody@"
    away = named.("/away", nil)
    assert away.status == 409 and away.resp_body =~ "sends its visitor to /log-in"

    # A request from outside cannot say who it is.
    refute get("/hi?live_embed_as=grace@example.com").resp_body =~ "Grace"
  end

  test "an image is given to who has the ticket, and nothing that is no image" do
    ticket = ticket(page(LiveEmbed.token(@seed, "/hi")).resp_body)
    image = &get("/_embed/image?" <> URI.encode_query(src: &1, ticket: &2))

    assert image.("/dot.svg", ticket).resp_body =~ "data:image/svg+xml"
    assert image.("/dot.svg", "made-up").status == 404
    assert image.("/secret.txt", ticket).status == 404
    assert image.("https://elsewhere.example/a.png", ticket).status == 404
  end

  test "without the project's key there is no page, and off it is not there at all" do
    <<signature::binary-size(64), _::binary>> =
      Base.url_decode64!(LiveEmbed.token(@seed, "/hi"), padding: false)

    another = :erlang.term_to_binary({"/there", nil, System.system_time(:second)})
    changed = Base.url_encode64(signature <> another, padding: false)
    # The public key is no secret, and signs nothing.
    public = Base.url_decode64!(LiveEmbed.public_key(@seed), padding: false)

    for token <- [
          nil,
          "x",
          changed,
          signed(@seed, -601),
          LiveEmbed.token(public, "/hi"),
          LiveEmbed.token(String.duplicate("a", 32), "/hi")
        ],
        do: assert(get("/_embed/page?" <> URI.encode_query(token: token || "")).status == 401)

    Application.put_env(:live_embed_test, :live_embed, false)

    # The application answers as it does for any page it does not have.
    assert_raise ArgumentError, ~r/no "404"/, fn ->
      page(LiveEmbed.token(@seed, "/hi"))
    end
  end
end
