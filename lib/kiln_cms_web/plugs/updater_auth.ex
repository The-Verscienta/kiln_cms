defmodule KilnCMSWeb.Plugs.UpdaterAuth do
  @moduledoc """
  Authenticates the updater's routes (`/api/updater/*`, ADR 0121): a request
  must present `Authorization: Bearer kilnup_…`, the token of a
  `KilnCMS.Security.UpdaterCredential`, and then runs as
  `KilnCMS.Security.Updater`, the Ash actor.

  The token is found the way `KilnCMSWeb.Plugs.ApiKeyAuth.presented_key/1`
  finds a key: under a `Bearer` scheme in any case, in any `authorization`
  value, the first `kilnup_…` deciding. `KilnCMS.Security.UpdaterAuth` judges
  it against `KilnCMSWeb.Plugs.ClientIp.access_ip/1`, the client address every
  other credential check uses: unknown, which a bound credential refuses, when
  a proxy did not say who the client is.

  ## One refusal

  No token, a token of another kind (an API key, a JWT), an unknown, revoked
  or expired one, and a live one presented from outside its networks all get
  the same answer, so it does not say which check failed:

      401
      www-authenticate: Bearer error="invalid_token"

  with `KilnCMSWeb.ApiError`'s envelope as the body, its `code`
  `invalid_updater_token`.

  This pipeline reads no session and no API key, so a signed-in browser or a
  valid `kiln_…` key gets that answer too.
  """
  @behaviour Plug

  import Plug.Conn

  alias KilnCMS.Security.Recorder
  alias KilnCMS.Security.UpdaterAuth
  alias KilnCMSWeb.ApiError
  alias KilnCMSWeb.BearerAuth
  alias KilnCMSWeb.Plugs.ClientIp

  @token_prefix UpdaterAuth.token_prefix()

  @impl true
  def init(opts), do: opts

  @impl true
  def call(conn, _opts) do
    with {:ok, token} <- presented_token(conn),
         {:ok, updater} <-
           UpdaterAuth.authenticate(
             token,
             ClientIp.access_ip(conn),
             Recorder.request_context(conn)
           ) do
      Ash.PlugHelpers.set_actor(conn, updater)
    else
      :error -> refuse(conn)
    end
  end

  @doc """
  The updater token `conn` presents, unverified: the first `kilnup_…` token
  under a `Bearer` scheme (any case) across every `authorization` value, or
  `:error`. Pure; reads only the headers.
  """
  @spec presented_token(Plug.Conn.t()) :: {:ok, String.t()} | :error
  def presented_token(conn) do
    conn
    |> get_req_header("authorization")
    |> Enum.find_value(:error, fn value ->
      case BearerAuth.parse(value) do
        {:bearer, @token_prefix <> _ = token} -> {:ok, token}
        _other -> nil
      end
    end)
  end

  @doc """
  The one refusal, sent and halted. Public for
  `KilnCMSWeb.UpdaterController`, which answers with it when a credential
  the plug admitted is found revoked or expired by the time its claim holds
  the request's lock.
  """
  @spec refuse(Plug.Conn.t()) :: Plug.Conn.t()
  def refuse(conn) do
    conn
    |> put_resp_header("www-authenticate", ~s(Bearer error="invalid_token"))
    |> ApiError.send(
      :unauthorized,
      "invalid_updater_token",
      "A valid updater token is required."
    )
    |> halt()
  end
end
