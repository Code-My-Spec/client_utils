# Compiled only where the project has phoenix_test (an optional dependency).
if Code.ensure_loaded?(PhoenixTest) do
  defmodule ClientUtils.JourneyStage do
    @moduledoc """
    A walk's visits, which wait for the LiveView socket, and its slides: with
    `CMS_JOURNEY_SLIDES_DIR` set, each stage's screenshot and the journey's
    slideshow `<dir>/<journey>.html` (each stage's name above its image, in
    stage order). A session that is not a browser takes no screenshot, and with
    the variable unset nothing is saved.
    """
    @slides_env "CMS_JOURNEY_SLIDES_DIR"

    # Resolves once the page's LiveView root has joined (or there is none); rejects after 10s.
    @await_connected_js """
    new Promise((resolve, reject) => {
      const started = Date.now();
      const tick = () => {
        const root = document.querySelector("[data-phx-main]") || document.querySelector("[data-phx-session]");
        if (!root || root.classList.contains("phx-connected")) return resolve(true);
        if (Date.now() - started > 10000) return reject(new Error("LiveView did not connect within 10s"));
        setTimeout(tick, 50);
      };
      tick();
    })
    """

    @doc """
    Waits until the page's LiveView has joined; any session but a Playwright one
    comes back as it was.

    An action that visits and then interacts needs this after the visit: `visit/2` resolves on page load, before
    the socket joins, and a `select/3` or click sent in that gap is dropped.
    """
    def connected(%{__struct__: PhoenixTest.Playwright} = session),
      do: PhoenixTest.Playwright.evaluate(session, @await_connected_js)

    def connected(session), do: session

    @doc "`PhoenixTest.visit/2`, then `connected/1`: the visit a stage's action should use."
    def visit(session, path),
      do: session |> PhoenixTest.visit(path) |> assets_built() |> connected()

    @doc """
    `PhoenixTest.within/3` in the one `selector` that shows `text`, for pressing the
    button in a row: `in_row(session, "li", "Order tiles", &click_button(&1, "Archive"))`.

    The two drivers have no selector for "contains this text" in common.
    """
    def in_row(session, selector, text, fun),
      do: PhoenixTest.within(session, row(session, selector, text), fun)

    defp row(%{__struct__: PhoenixTest.Playwright}, selector, text),
      do: "#{selector}:has-text(#{inspect(text)})"

    # :lexbor-contains sees only an element's own text, so a row whose text is in a child needs :has.
    # shortcut: it also matches nothing for text over 16 bytes, so the text is matched in pieces that
    # one element must hold in any order; go back to the whole text when lexbor is fixed.
    defp row(_session, selector, text) do
      contains =
        ~r/.{1,4}/su
        |> Regex.scan(text)
        |> Enum.map_join(fn [piece] -> ":lexbor-contains(#{inspect(piece)})" end)

      "#{selector}:is(#{contains}, :has(#{contains}))"
    end

    # A LiveView page whose app.js never loaded has no socket, so every click is
    # dropped and the stage fails on a missing element, which reads as a walk bug.
    @assets_built_js "!document.querySelector('[data-phx-main],[data-phx-session]') || !!window.liveSocket"

    defp assets_built(%{__struct__: PhoenixTest.Playwright} = session) do
      PhoenixTest.Playwright.evaluate(session, @assets_built_js, fn
        true -> :ok
        _missing -> raise "assets not built: run MIX_ENV=test mix assets.build"
      end)
    end

    defp assets_built(session), do: session

    @doc """
    With `CMS_JOURNEY_SLIDES_DIR` set and a browser `session`, saves its
    screenshot as `journey`'s next slide, `<dir>/<journey>/NN-<name>.png`, and
    rewrites `<dir>/<journey>.html`. Returns the slides so far; `slides` is what
    the last call returned, `[]` for a journey's first, which starts its folder
    afresh so a rerun never shows an earlier run's pictures.
    """
    def slide(slides, session, journey, name),
      do: slide(slides, session, journey, name, System.get_env(@slides_env))

    defp slide(slides, %{__struct__: PhoenixTest.Playwright} = session, journey, name, dir)
         when dir not in [nil, ""] do
      folder = Path.join(dir, journey)
      if slides == [], do: File.rm_rf!(folder)
      File.mkdir_p!(folder)

      file =
        Path.join(
          journey,
          "#{String.pad_leading(Integer.to_string(length(slides) + 1), 2, "0")}-#{slug(name)}.png"
        )

      {:ok, png} = PlaywrightEx.Page.screenshot(session.page_id, full_page: true, timeout: 15_000)
      File.write!(Path.join(dir, file), Base.decode64!(png))

      slides = slides ++ [%{name: name, file: file}]
      File.write!(Path.join(dir, journey <> ".html"), slideshow(journey, slides))
      slides
    end

    defp slide(slides, _session, _journey, _name, _dir), do: slides

    defp slug(text) do
      text
      |> String.downcase()
      |> String.replace(~r/[^a-z0-9]+/, "-")
      |> String.trim("-")
    end

    defp slideshow(journey, slides) do
      body =
        Enum.map_join(slides, "\n", fn slide ->
          """
          <section>
          <h2>#{escape(slide.name)}</h2>
          <img src="#{escape(slide.file)}" alt="#{escape(slide.name)}">
          </section>
          """
        end)

      """
      <!DOCTYPE html>
      <html>
      <head><meta charset="utf-8"><title>#{escape(journey)}</title>
      <style>body{font-family:system-ui;max-width:1280px;margin:2rem auto}img{max-width:100%;border:1px solid #ccc}section{margin-bottom:3rem}</style>
      </head>
      <body>
      <h1>#{escape(journey)}</h1>
      #{body}
      </body>
      </html>
      """
    end

    defp escape(text), do: text |> Phoenix.HTML.html_escape() |> Phoenix.HTML.safe_to_string()
  end
end
