defmodule ClientUtils.LiveEmbed do
  @moduledoc """
  Serves one of this application's pages to be shown live inside a sandboxed
  frame somewhere else, a chat's view for one: no cookie, no address of its own.

      # in the endpoint, before every other plug
      plug ClientUtils.LiveEmbed, otp_app: :my_app

  Off unless the application names the public key of who may ask for its
  pages, and never meant for production. The key is no secret: it is kept in
  the repository, so every copy of the application has it.

      config :my_app, :live_embed, "the project's public key"

  `GET /_embed/page?token=T` gives the page as one HTML document, its styles,
  images and `app.js` inline. `T` is `token/2`: signed with the private half
  of that key, it names the page and lasts ten minutes. The page is asked of the
  application itself, in process, and the cookies it sets never leave: they go
  into the document as a ticket only this application can open. The page's
  LiveSocket is pointed at `/_embed/live/websocket`, where the ticket stands
  for the cookies, and Phoenix takes the connection as any other.

  A token may name who the page is seen by (`token/3`). The application signs
  them in with `ClientUtils.LiveEmbed.SignIn`, in its browser pipeline. A link
  to another page of the application opens it in the same frame, as the same
  visitor.

  Where the application reloads its code, in development, the page shown follows
  every edit: it is asked for again when `Phoenix.LiveReloader` says a file changed.

  Whoever has the document has the page as the visitor it was made for, until
  the ticket runs out.
  """

  @behaviour Plug
  import Plug.Conn

  @salt "cms live embed"
  @page_age 600
  @ticket_age 8 * 60 * 60

  @doc """
  A token for the page at `path`, signed with `seed`, 32 bytes only the signer
  has, as the user with the email `as` sees it, or, with none, a visitor not
  signed in.
  """
  @spec token(<<_::256>>, String.t(), String.t() | nil) :: String.t()
  def token(<<_::256>> = seed, "/" <> _ = path, as \\ nil) do
    said = :erlang.term_to_binary({path, as, System.system_time(:second)})
    signature = :crypto.sign(:eddsa, :none, @salt <> said, [seed, :ed25519])
    Base.url_encode64(signature <> said, padding: false)
  end

  @doc "The public key of `seed`, for the application's `:live_embed`."
  @spec public_key(<<_::256>>) :: String.t()
  def public_key(<<_::256>> = seed) do
    {key, _seed} = :crypto.generate_key(:eddsa, :ed25519, seed)
    Base.url_encode64(key, padding: false)
  end

  defp verify(key, token) do
    with {:ok, key} <- Base.url_decode64(key, padding: false),
         {:ok, <<signature::binary-size(64), said::binary>>} <-
           Base.url_decode64(token || "", padding: false),
         true <- :crypto.verify(:eddsa, :none, @salt <> said, signature, [key, :ed25519]),
         {path, as, at} = Plug.Crypto.non_executable_binary_to_term(said, [:safe]),
         true <- System.system_time(:second) - at < @page_age do
      {:ok, {path, as}}
    else
      _refused -> {:error, :invalid}
    end
  end

  @impl true
  def init(opts), do: Keyword.fetch!(opts, :otp_app)

  @impl true
  def call(%{path_info: ["_embed" | rest]} = conn, otp_app) do
    case Application.get_env(otp_app, :live_embed) do
      <<_, _::binary>> = key -> conn |> fetch_query_params() |> embed(rest, key) |> halt()
      _off -> conn
    end
  end

  def call(conn, _otp_app), do: conn

  # A page is asked for with a token, or, from a page already shown, with its ticket.
  defp embed(conn, ["page"], key) do
    conn = put_resp_header(conn, "access-control-allow-origin", "*")

    with {:error, _} <- verify(key, conn.query_params["token"]),
         {:error, _} <- opened(conn) do
      send_resp(conn, 401, "")
    else
      {:ok, {path, as}} -> page(conn, path, as, "")
      {:ok, cookies} -> page(conn, conn.query_params["path"] || "/", nil, cookies)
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

  # Phoenix's own live reload, where the application has it: it says that a file changed, and nothing else is asked of it.
  defp embed(conn, ["reload", "websocket"], _key) do
    with {:ok, _cookies} <- opened(conn),
         true <- reloads?(conn) do
      path = ["phoenix", "live_reload", "socket", "websocket"]
      socket(conn, path, "")
    else
      _ -> send_resp(conn, 404, "")
    end
  end

  # The ticket stands for the cookies. The frame's origin is opaque, so it is the ticket that says who may connect.
  defp embed(conn, ["live", "websocket"], _key) do
    case opened(conn) do
      {:ok, cookies} -> socket(conn, ["live", "websocket"], cookies)
      {:error, _reason} -> send_resp(conn, 401, "")
    end
  end

  defp embed(conn, _rest, _key), do: send_resp(conn, 404, "")

  defp socket(conn, path, cookies) do
    endpoint = conn.private.phoenix_endpoint

    conn
    |> delete_req_header("origin")
    |> put_req_header("cookie", cookies)
    |> Map.merge(%{
      path_info: path,
      request_path: "/" <> Enum.join(path, "/"),
      cookies: %Plug.Conn.Unfetched{aspect: :cookies},
      req_cookies: %Plug.Conn.Unfetched{aspect: :cookies}
    })
    |> endpoint.socket_dispatch([])
  end

  defp reloads?(conn) do
    endpoint = conn.private.phoenix_endpoint
    endpoint.config(:code_reloader) == true and endpoint.config(:live_reload) != nil
  end

  defp opened(conn) do
    ticket = conn.query_params["ticket"]
    Plug.Crypto.decrypt(secret(conn), @salt, ticket, max_age: @ticket_age)
  end

  defp page(conn, "/" <> _ = path, as, held) do
    page = get(conn, path, as, held)

    case page do
      %{status: 200} ->
        cookies =
          held
          |> held()
          |> Map.merge(set(page))
          |> Enum.map_join("; ", &"#{elem(&1, 0)}=#{elem(&1, 1)}")

        ticket = Plug.Crypto.encrypt(secret(conn), @salt, cookies, max_age: @ticket_age)

        conn
        |> put_resp_content_type("text/html")
        |> put_resp_header("cache-control", "no-store")
        |> send_resp(200, document(conn, path, page.resp_body, ticket))

      %{status: status} when status in 300..399 ->
        send_resp(
          conn,
          409,
          "This page sends its visitor to #{hd(get_resp_header(page, "location"))}."
        )

      %{private: %{live_embed_nobody: email}} ->
        send_resp(conn, 409, "Nobody here has the email #{email}.")

      %{status: status} ->
        send_resp(conn, 409, "The app answered #{status}.")
    end
  end

  defp page(conn, _path, _as, _held), do: send_resp(conn, 404, "")

  defp held(cookies), do: Plug.Conn.Cookies.decode(cookies)

  defp set(page),
    do: for({name, %{value: value}} <- page.resp_cookies, into: %{}, do: {name, value})

  # The application's own answer to a visitor's request, asked in process. Who it is asked as is said where no
  # request from outside can say it.
  defp get(conn, path, as \\ nil, cookies \\ "") do
    endpoint = conn.private.phoenix_endpoint

    %Plug.Conn{}
    |> Plug.Adapters.Test.Conn.conn(:get, path, nil)
    |> Map.merge(%{host: conn.host, port: conn.port, scheme: conn.scheme})
    |> put_req_header("cookie", cookies)
    |> put_private(:live_embed_as, as)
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
      ticket: ticket,
      reloads: reloads?(conn)
    }

    html
    |> String.replace(~r{<script\b.*?</script>}s, "")
    |> String.replace(~r{<link\b[^>]*>}, "")
    |> String.replace(~r{<meta\b[^>]*http-equiv[^>]*>}i, "")
    # Phoenix's own reloader comes in a frame, which would load the whole address again.
    |> String.replace(~r{<iframe\b[^>]*/phoenix/live_reload/[^>]*>\s*</iframe>}, "")
    |> then(
      &Regex.replace(~r{(<img\b[^>]*\bsrc=")(/[^"]+)(")}, &1, fn _, a, src, b ->
        a <> data(conn, src) <> b
      end)
    )
    |> String.replace(
      "<head>",
      IO.iodata_to_binary([
        "<head>",
        ~s(<base href="#{Plug.HTML.html_escape(said.page)}">),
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
      for (const name of ['localStorage', 'sessionStorage']) Object.defineProperty(window, name, { value: store(), configurable: true });
      let cookie = '';
      Object.defineProperty(document, 'cookie', { configurable: true, get: () => cookie, set: (v) => { cookie = v } });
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
      // A link to another page of the app is opened here. LiveView follows its own patches; anything else would
      // take the frame off to an address it may not load.
      const note = (words) => { const p = document.createElement('p'); p.textContent = words; p.setAttribute('role', 'status'); p.style = 'position:fixed;bottom:12px;left:12px;right:12px;z-index:99999;margin:0;padding:10px 14px;border-radius:8px;background:#222;color:#fff;font:14px system-ui'; document.body.append(p); setTimeout(() => p.remove(), 6000); };
      const go = (path) => fetch(at.http + '/_embed/page?' + new URLSearchParams({ path, ticket: at.ticket }))
        .then(async (r) => { const html = await r.text(); if (!r.ok) return note(html); const y = scrollY; window.liveSocket?.disconnect(); document.open(); document.write(html); document.close(); scrollTo(0, y); });
      window.addEventListener('click', (e) => {
        const link = e.target.closest?.('a[href]');
        if (!link || e.defaultPrevented || e.metaKey || e.ctrlKey || link.dataset.phxLink === 'patch') return;
        const href = link.getAttribute('href');
        if (href.startsWith('#')) return;
        const to = new URL(href, at.page);
        e.preventDefault(); e.stopImmediatePropagation();
        if (to.origin === new URL(at.page).origin) go(to.pathname + to.search);
      }, true);
      const Real = window.RealWebSocket ??= window.WebSocket;
      // One watch a frame, whichever page it shows. An edit saves several files: they are one change.
      const watch = () => {
        const ws = window.edits = new Real(at.socket + '/_embed/reload/websocket?' + new URLSearchParams({ vsn: '2.0.0', ticket: at.ticket }));
        const beat = setInterval(() => ws.readyState === 1 && ws.send('[null,"0","phoenix","heartbeat",{}]'), 30000);
        ws.onopen = () => ws.send('["1","1","phoenix:live_reload","phx_join",{}]');
        ws.onmessage = (e) => { if (JSON.parse(e.data)[3] === 'assets_change') { clearTimeout(window.edited); window.edited = setTimeout(() => { const page = new URL(at.page); go(page.pathname + page.search); }, 300); } };
        ws.onclose = () => { clearInterval(beat); if (window.edits === ws) setTimeout(() => window.edits === ws && watch(), 3000); };
      };
      const before = window.edits; window.edits = null; before?.close();
      if (at.reloads) watch();
      window.WebSocket = class extends Real {
        constructor(url, protocols) {
          const query = new URLSearchParams(String(url).split('?')[1] || '');
          query.set('ticket', at.ticket);
          super(at.socket + '/_embed/live/websocket?' + query, protocols);
        }
        send(data) { super.send(typeof data === 'string' ? data.replaceAll('about:srcdoc', at.page).replaceAll('about://', at.http) : data) }
      };
    }
    """
  end

  defp secret(conn), do: conn.secret_key_base
end
