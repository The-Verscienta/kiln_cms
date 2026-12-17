defmodule KilnCMSWeb.KnownDeviceCookie do
  @moduledoc """
  Reads and writes the known-device cookie, the web half of
  `KilnCMS.Accounts.KnownDevice` (which says what it holds and when it
  vouches).

  Written only by a sign-in that completed every factor, in
  `KilnCMSWeb.AuthController.establish_session/5` and the passkey ceremony
  (`KilnCMSWeb.PasskeyController`). Never for a first factor still waiting
  for its second, never by the API, and never when a remember-me cookie
  restores a session: that proves only that the browser was remembered.

  Read only on the sign-in surface (`KilnCMSWeb.Plugs.SecurityContext`, the
  `:browser_auth` pipeline), and kept at sign-out: "this browser signed in to
  this account before" stays true after it signs out.

  Its attributes are the remember-me cookie's
  (`KilnCMSWeb.SessionCookie.known_device_options/1`): `HttpOnly`,
  `SameSite=Lax`, `Path=/`, no `Domain`, and in production `Secure` with the
  `__Host-` prefix, so it is sent only to the host that set it.
  """
  import Plug.Conn

  alias KilnCMS.Accounts.KnownDevice
  alias KilnCMSWeb.SessionCookie

  # Same flag the session cookie rides: `__Host-` is honoured only alongside
  # `Secure`, and dev/test/e2e serve over plain HTTP.
  @secure_cookies Application.compile_env(:kiln_cms, :secure_session_cookie, false)
  @cookie SessionCookie.known_device_key(@secure_cookies)

  @doc "The cookie's name in this build."
  @spec name() :: String.t()
  def name, do: @cookie

  @doc """
  The `secret_key_base` the cookie is encrypted under: the endpoint's. Read
  from the endpoint rather than app env, which does not hold it.
  """
  @spec secret_key_base() :: String.t()
  def secret_key_base, do: KilnCMSWeb.Endpoint.config(:secret_key_base)

  @doc """
  Adds `user` on this request's site to the browser's cookie and writes it
  back. Leaves the conn as it was when the request has no site or the
  account cannot be read.
  """
  @spec put(Plug.Conn.t(), %{required(:id) => String.t(), optional(atom()) => term()}) ::
          Plug.Conn.t()
  def put(conn, user) do
    with %{id: org_id} when is_binary(org_id) <- conn.assigns[:current_org],
         {:ok, value} <- KnownDevice.mint(read(conn), user, org_id, secret_key_base()) do
      put_resp_cookie(
        conn,
        @cookie,
        value,
        Keyword.put(
          SessionCookie.known_device_options(@secure_cookies),
          :max_age,
          KnownDevice.max_age()
        )
      )
    else
      _none -> conn
    end
  end

  @doc "The raw value the browser sent, or `nil`."
  @spec read(Plug.Conn.t()) :: String.t() | nil
  def read(conn) do
    case fetch_cookies(conn).req_cookies[@cookie] do
      value when is_binary(value) and value != "" -> value
      _none -> nil
    end
  end
end
