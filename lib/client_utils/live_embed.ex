defmodule ClientUtils.LiveEmbed do
  @moduledoc """
  Serves one of this application's pages to be shown live inside a sandboxed
  frame somewhere else, a chat's view for one: no cookie, no address of its own.

      # in the endpoint, before every other plug
      plug ClientUtils.LiveEmbed, otp_app: :my_app

  Off unless the application says so, and never meant for production:

      config :my_app, :live_embed, true

  `GET /_embed/page?token=T` gives the page as one HTML document, its styles,
  images and `app.js` inline. `T` is `token/2`: signed with the project's
  deploy key, it names the page and lasts ten minutes. The page is asked of the
  application itself, in process, and the cookies it sets never leave: they go
  into the document as a ticket only this application can open. The page's
  LiveSocket is pointed at `/_embed/live/websocket`, where the ticket stands
  for the cookies, and Phoenix takes the connection as any other.

  Whoever has the document has the page as the visitor it was made for, until
  the ticket runs out.
  """

  @behaviour Plug
  import Plug.Conn

  @salt "cms live embed"
  @page_age 600
  @ticket_age 8 * 60 * 60

  @doc "A token for the page at `path`, signed with the application's deploy key."
  @spec token(String.t(), String.t()) :: String.t()
  def token(deploy_key, "/" <> _ = path), do: Plug.Crypto.sign(pad(deploy_key), @salt, path)

  @impl true
  def init(opts), do: Keyword.fetch!(opts, :otp_app)

  @impl true
  def call(%{path_info: ["_embed" | rest]} = conn, otp_app) do
    key = Application.get_env(otp_app, :deploy_key)

    if Application.get_env(otp_app, :live_embed, false) and is_binary(key) and key != "",
      do: conn |> fetch_query_params() |> embed(rest, key) |> halt(),
      else: conn
  end

  def call(conn, _otp_app), do: conn

  defp embed(conn, ["page"], key) do
    conn = put_resp_header(conn, "access-control-allow-origin", "*")

    case Plug.Crypto.verify(pad(key), @salt, conn.query_params["token"], max_age: @page_age) do
      {:ok, path} -> page(conn, path)
      {:error, _reason} -> send_resp(conn, 401, "")
    end
  end

  # An image the page comes to show once it is live, as a data URI: the frame may load no other.
  defp embed(conn, ["image"], _key) do
    conn = put_resp_header(conn, "access-control-allow-origin", "*")

    with {:ok, _cookies} <- opened(conn),
         "/" <> _ = src <- conn.query_params["src"],
         "data:image/" <> _ = data <- data(conn, src) do
      send_resp(conn, 200, data)
    else
      _ -> send_resp(conn, 404, "")
    end
  end

  # The ticket stands for the cookies. The frame's origin is opaque, so it is the ticket that says who may connect.
  defp embed(conn, ["live", "websocket"], _key) do
    case opened(conn) do
      {:ok, cookies} ->
        endpoint = conn.private.phoenix_endpoint

        conn
        |> delete_req_header("origin")
        |> put_req_header("cookie", cookies)
        |> Map.merge(%{
          path_info: ["live", "websocket"],
          request_path: "/live/websocket",
          cookies: %Plug.Conn.Unfetched{aspect: :cookies},
          req_cookies: %Plug.Conn.Unfetched{aspect: :cookies}
        })
        |> endpoint.socket_dispatch([])

      {:error, _reason} ->
        send_resp(conn, 401, "")
    end
  end

  defp embed(conn, _rest, _key), do: send_resp(conn, 404, "")

  defp opened(conn) do
    ticket = conn.query_params["ticket"]
    Plug.Crypto.decrypt(secret(conn), @salt, ticket, max_age: @ticket_age)
  end

  defp page(conn, path) do
    case get(conn, path) do
      %{status: 200} = page ->
        ticket =
          Plug.Crypto.encrypt(secret(conn), @salt, cookies(page), max_age: @ticket_age)

        conn
        |> put_resp_content_type("text/html")
        |> put_resp_header("cache-control", "no-store")
        |> send_resp(200, document(conn, path, page.resp_body, ticket))

      %{status: status} ->
        send_resp(conn, 502, "the page answered #{status}")
    end
  end

  defp cookies(page),
    do:
      Enum.map_join(page.resp_cookies, "; ", fn {name, %{value: value}} -> "#{name}=#{value}" end)

  # The application's own answer to a visitor's request, asked in process.
  defp get(conn, path) do
    endpoint = conn.private.phoenix_endpoint

    %Plug.Conn{}
    |> Plug.Adapters.Test.Conn.conn(:get, path, nil)
    |> Map.merge(%{host: conn.host, port: conn.port, scheme: conn.scheme})
    |> endpoint.call(endpoint.init([]))
    |> fetch_cookies()
  end

  defp document(conn, path, html, ticket) do
    app = ~r{<script\b[^>]*\bsrc="([^"]*/assets/[^"]*app[^"]*\.js[^"]*)"[^>]*>\s*</script>}
    script = with [_, src] <- Regex.run(app, html), do: asset(conn, src)

    styles =
      for [tag, href] <- Regex.scan(~r{<link\b[^>]*\bhref="([^"]+\.css[^"]*)"[^>]*>}, html),
          tag =~ "stylesheet",
          do: ["<style>", asset(conn, href), "</style>"]

    {scheme, at} = address(conn)
    socket = if scheme == "https", do: "wss", else: "ws"

    said = %{
      page: "#{scheme}://#{at}#{path}",
      http: "#{scheme}://#{at}",
      socket: "#{socket}://#{at}",
      ticket: ticket
    }

    html
    |> String.replace(~r{<script\b.*?</script>}s, "")
    |> String.replace(~r{<link\b[^>]*>}, "")
    |> String.replace(~r{<meta\b[^>]*http-equiv[^>]*>}i, "")
    |> then(
      &Regex.replace(~r{(<img\b[^>]*\bsrc=")(/[^"]+)(")}, &1, fn _, a, src, b ->
        a <> data(conn, src) <> b
      end)
    )
    |> String.replace(
      "<head>",
      IO.iodata_to_binary([
        "<head>",
        styles,
        script_tag(["(", stand_ins(), ")(", encode(said), ")"])
      ]),
      global: false
    )
    |> String.replace(
      "</body>",
      IO.iodata_to_binary([script_tag(script || "", ~s( type="module")), "</body>"]),
      global: false
    )
  end

  # Where the visitor reached this application. Behind a proxy that ends the TLS, the connection itself is
  # plain and on a port of the inside, and says neither.
  defp address(conn) do
    case get_req_header(conn, "x-forwarded-proto") do
      [scheme | _] -> {scheme, conn.host}
      [] -> {to_string(conn.scheme), "#{conn.host}:#{conn.port}"}
    end
  end

  defp asset(conn, src), do: get(conn, src).resp_body

  defp data(conn, src) do
    page = get(conn, src)
    [type | _] = get_resp_header(page, "content-type") ++ ["application/octet-stream"]
    if page.status == 200, do: "data:#{type};base64,#{Base.encode64(page.resp_body)}", else: src
  end

  # Inline, a `</script` or a `<!--` in the code would end the element early.
  defp script_tag(code, attrs \\ "") do
    code =
      code
      |> IO.iodata_to_binary()
      |> String.replace(~r{</script}i, "<\\/script")
      |> String.replace("<!--", "<\\!--")

    ["<script", attrs, ">", code, "</script>"]
  end

  defp encode(map), do: Jason.encode!(map)

  # What a sandboxed document has none of, and app.js expects: storage, cookies, history, and an address.
  # The LiveSocket's connection goes to the application's own, with the ticket; what it says of the page it is on
  # is the page's real address, since the frame's is about:srcdoc.
  defp stand_ins do
    ~S"""
    (at) => {
      const store = () => { const m = new Map(); return {
        getItem: (k) => m.has(k) ? m.get(k) : null, setItem: (k, v) => void m.set(k, String(v)),
        removeItem: (k) => void m.delete(k), clear: () => m.clear(), key: (i) => [...m.keys()][i] ?? null,
        get length() { return m.size } } };
      for (const name of ['localStorage', 'sessionStorage']) Object.defineProperty(window, name, { value: store() });
      let cookie = '';
      Object.defineProperty(document, 'cookie', { get: () => cookie, set: (v) => { cookie = v } });
      history.pushState = history.replaceState = () => {};
      const seen = new Map();
      const show = (img) => {
        const src = img.getAttribute('src') || '';
        if (!/^\/(?!\/)/.test(src)) return;
        img.removeAttribute('src');
        if (!seen.has(src)) seen.set(src, fetch(at.http + '/_embed/image?' + new URLSearchParams({ src, ticket: at.ticket })).then((r) => r.ok ? r.text() : ''));
        seen.get(src).then((data) => { if (data) img.src = data });
      };
      new MutationObserver((changes) => { for (const c of changes) {
        if (c.type === 'attributes') { if (c.target.tagName === 'IMG') show(c.target); }
        else for (const n of c.addedNodes) if (n.querySelectorAll) { if (n.tagName === 'IMG') show(n); n.querySelectorAll('img').forEach(show); }
      } }).observe(document, { subtree: true, childList: true, attributes: true, attributeFilter: ['src'] });
      const Real = window.WebSocket;
      window.WebSocket = class extends Real {
        constructor(url, protocols) {
          const query = new URLSearchParams(String(url).split('?')[1] || '');
          query.set('ticket', at.ticket);
          super(at.socket + '/_embed/live/websocket?' + query, protocols);
        }
        send(data) { super.send(typeof data === 'string' ? data.replaceAll(location.href, at.page) : data) }
      };
    }
    """
  end

  defp secret(conn), do: conn.secret_key_base

  # Plug.Crypto wants 20 bytes of secret at least; a short key is stretched, never padded with what is known.
  defp pad(key), do: :crypto.hash(:sha256, key) |> Base.encode16()
end
