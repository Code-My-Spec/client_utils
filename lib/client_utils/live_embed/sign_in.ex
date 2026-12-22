defmodule ClientUtils.LiveEmbed.SignIn do
  @moduledoc """
  Signs in whoever a page is embedded for (`ClientUtils.LiveEmbed.token/3`).

      # in the :browser pipeline, after :fetch_session
      plug ClientUtils.LiveEmbed.SignIn, context: MyApp.Accounts

  `context` finds a user by email and gives them a session token, as
  `phx.gen.auth` writes it: `get_user_by_email/1`, `generate_user_session_token/1`.
  Only the embedding says who, inside the application: no request can.
  """

  @behaviour Plug
  import Plug.Conn

  @impl true
  def init(opts), do: Keyword.fetch!(opts, :context)

  @impl true
  def call(%{private: %{live_embed_as: "" <> email}} = conn, context) do
    case context.get_user_by_email(email) do
      nil ->
        conn |> put_private(:live_embed_nobody, email) |> send_resp(404, "") |> halt()

      user ->
        token = context.generate_user_session_token(user)
        conn |> configure_session(renew: true) |> put_session(:user_token, token)
    end
  end

  def call(conn, _context), do: conn
end
