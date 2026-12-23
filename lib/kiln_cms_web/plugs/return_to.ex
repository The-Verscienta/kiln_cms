defmodule KilnCMSWeb.Plugs.ReturnTo do
  @moduledoc """
  Remembers the console page a signed-out visitor asked for, so signing in goes
  back to it.

  The console's pages are LiveViews, and the hook that refuses a signed-out
  visitor (`KilnCMSWeb.LiveUserAuth`) can redirect but not write the session.
  So the address is kept here, on the request ahead of it, under the session's
  `:return_to`. `KilnCMSWeb.AuthController.sign_in_destination/2` reads it for
  every way of signing in (checking again that it is a local path) and the
  completed sign-in deletes it, so it is used once.

  Two modes:

    * `:remember` — on the console's scope only, **never on `:browser`**. That
      pipeline serves the public site, whose pages a shared cache may store
      (#699), and a session write there would put a `Set-Cookie` on them. It
      acts only on a signed-out `GET` for a page in one of the console's gated
      live sessions: not a download (sign-in would start one instead of
      opening a page), not `/setup`, not a `HEAD`, and never a sign-in or
      sign-out page, which live in other sessions.
    * `:resume` — last on `:browser_auth`. A remember-me cookie is read only
      there, so a remembered visitor is also sent to `/sign-in` first. Nothing
      of theirs passes `AuthController`, so this is where they go back to the
      page.

  The address is a destination, not a permission: the page asked for still
  decides who may open it, and an account its site holds for a second factor
  still goes to set one up first (`KilnCMSWeb.SecondFactorGate`).
  """
  @behaviour Plug

  import Plug.Conn

  alias KilnCMSWeb.Plugs.RememberMeSignIn
  alias KilnCMSWeb.SafeRedirect

  @key :return_to

  # The live sessions behind `LiveUserAuth`'s editor and admin gates. A plugin's
  # console pages are compiled into the same two.
  @console_sessions [:editor_routes, :admin_routes]

  # The session is a cookie, which a browser drops (and Plug refuses to write)
  # past 4096 bytes, and it also has to carry the pending second factor and an
  # SSO flow's parameters. A longer address is kept without its query.
  @max_bytes 512

  @impl true
  def init(mode) when mode in [:remember, :resume], do: mode

  @impl true
  def call(conn, :remember) do
    if is_nil(conn.assigns[:current_user]) and console_page?(conn),
      do: remember(conn),
      else: conn
  end

  def call(%Plug.Conn{method: "GET", path_info: ["sign-in"]} = conn, :resume) do
    path = get_session(conn, @key)

    if RememberMeSignIn.restored?(conn) and not is_nil(conn.assigns[:current_user]) and
         SafeRedirect.safe_local_path?(path) do
      conn
      |> delete_session(@key)
      |> Phoenix.Controller.redirect(to: path)
      |> halt()
    else
      conn
    end
  end

  def call(conn, :resume), do: conn

  defp console_page?(%Plug.Conn{
         method: "GET",
         private: %{phoenix_live_view: {_view, _opts, %{name: name}}} = private
       }),
       do: name in @console_sessions and not Map.get(private, :kiln_head?, false)

  defp console_page?(_conn), do: false

  # Nothing worth keeping (`//evil.example/editor` routes to the console too)
  # also forgets an earlier address: this is the page asked for last.
  defp remember(conn) do
    conn = put_resp_header(conn, "cache-control", "private, no-store")

    case address(conn) do
      nil -> delete_session(conn, @key)
      path -> put_session(conn, @key, path)
    end
  end

  defp address(%Plug.Conn{request_path: path, query_string: query}) do
    [path <> "?" <> query, path]
    |> Enum.drop(if query == "", do: 1, else: 0)
    |> Enum.find(&(byte_size(&1) <= @max_bytes and SafeRedirect.safe_local_path?(&1)))
  end
end
