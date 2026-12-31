defmodule KilnCMSWeb.SignInMarker do
  @moduledoc """
  How this browser session signed in, and whether it passed a second factor
  (#2247).

  One session key, `"sign_in"`, holding a map:

    * `"jti"` — the jti of the session token the marker describes;
    * `"method"` — how the first factor was passed, as
      `KilnCMS.Security.AuthEvents.method/1` names it (`"password"`,
      `"magic_link"`, `"sso"`, `"password_reset"`, …), `"passkey"` for a
      passkey sign-in, or `"remember_me"` for a session the remember-me cookie
      restored;
    * `"second_factor_at"` — Unix seconds when **Kiln** verified a second
      factor for this sign-in (the code prompt, the passkey step-up, or a
      passkey sign-in, which is both factors at once); absent otherwise;
    * `"provider"` — for an `"sso"` sign-in, `"operator"` when the operator's
      own provider (`OIDC_*`) made it and `"site"` when a site's own did;
      absent for every other method, and on an `"sso"` marker written before
      ADR 0125, which is not known to be either;
    * `"sso_second_factor_at"` — the provider's `auth_time` (Unix seconds),
      when the operator's provider vouched for a second step there and Kiln
      took it in place of its own prompt (ADR 0125); absent otherwise.

  ## Kiln's second step and the provider's are kept apart

  `second_factor_at` is what the actions that want a second step in the last
  15 minutes read (resetting a colleague's factor, changing the two-step
  policy, removing a passkey, `KilnCMS.CMS.Changes.SaverVerifiedSecondFactor`).
  The provider's step never counts for those, however recent: it is a separate
  key, and they don't read it. It counts only where the question is "did this
  sign-in pass a second step at all" (`KilnCMSWeb.SecondFactorGate.session_verified?/1`),
  and only while `OIDC_MFA_MAX_AGE` is set.

  When the session signed in is not stored: it is the session token's own
  `iat`, which `read/1` returns as `signed_in_at`.

  ## Keyed to the token, so a stale one reads as nothing

  The session outlives the token it was signed in with. An idle timeout or a
  "sign out everyone" drops the token and keeps the rest; a remember-me cookie
  then signs the same session in again. A marker that was simply a set of
  keys would be inherited by that next sign-in, and a session restored from a
  cookie would read as "verified with a passkey ten days ago". So the marker
  names the token it belongs to, and `read/1` answers only while that token is
  still the session's. Anything else — no marker, a marker for another token,
  a session from before this shipped — is `nil`, which a reader must treat as
  the weakest case: a password session with no second factor.

  Written once per sign-in by every path that establishes a session:
  `KilnCMSWeb.AuthController.complete_sign_in/5` (every strategy and both
  step-ups), `KilnCMSWeb.PasskeyController`, and
  `KilnCMSWeb.Plugs.RememberMeSignIn`. Sign-out clears the whole session.
  """
  import Plug.Conn

  @key "sign_in"
  @recovery_key "totp_recovery_login"
  @recovery_earned :kiln_recovery_login_earned

  @typedoc "What `read/1` returns for a session whose marker is current."
  @type t :: %{
          method: String.t(),
          provider: String.t() | nil,
          signed_in_at: DateTime.t() | nil,
          second_factor_at: DateTime.t() | nil,
          sso_second_factor_at: DateTime.t() | nil
        }

  @doc """
  Mark the session `conn` has just stored as signed in with `method`.

  Call **after** the token is in the session (`store_in_session/2`): the
  marker is keyed to it. A session without a token is left unmarked.

  Options:

    * `:second_factor?` — Kiln verified a second factor for this sign-in;
    * `:operator_sso?` — the first factor was the operator's provider;
    * `:sso_second_factor_at` — the provider's `auth_time`, when its second
      step stood in for Kiln's (only with `:operator_sso?`).
  """
  @spec put(Plug.Conn.t(), String.t(), keyword()) :: Plug.Conn.t()
  def put(conn, method, opts \\ []) when is_binary(method) do
    case claims(get_session(conn, "user_token")) do
      %{"jti" => jti} when is_binary(jti) ->
        marker =
          %{"jti" => jti, "method" => method}
          |> put_second_factor(Keyword.get(opts, :second_factor?, false))
          |> put_operator_sso(
            Keyword.get(opts, :operator_sso?, false),
            Keyword.get(opts, :sso_second_factor_at)
          )
          |> put_site_sso(method)

        conn |> put_session(@key, marker) |> bind_recovery_login(jti)

      _no_token ->
        conn |> delete_session(@key) |> delete_session(@recovery_key)
    end
  end

  @doc """
  Marks the sign-in being completed in this request as made with a recovery
  code (#786). `put/3`, which every sign-in door calls once the new token is
  stored, binds it to that token's jti; a mark no `put/3` binds in its own
  request never counts, and one from an earlier sign-in is dropped by the next.
  """
  @spec earn_recovery_login(Plug.Conn.t()) :: Plug.Conn.t()
  def earn_recovery_login(conn), do: Plug.Conn.put_private(conn, @recovery_earned, true)

  @doc """
  Whether the session's current token was signed in with a recovery code
  (#786): the waiver `KilnCMSWeb.TotpEnrolment` gives for replacing the
  authenticator app. A conn or a LiveView's session map.
  """
  @spec recovery_login?(Plug.Conn.t() | map()) :: boolean()
  def recovery_login?(%Plug.Conn{} = conn), do: recovery_login?(get_session(conn))

  def recovery_login?(%{} = session) do
    case {Map.get(session, @recovery_key), claims(Map.get(session, "user_token"))} do
      {jti, %{"jti" => jti}} when is_binary(jti) -> true
      _other -> false
    end
  end

  # Earned in this request (a conn private, so it never crosses requests): now
  # it names this token. Anything in the session is an earlier sign-in's, or
  # a value from before it was bound (`true`): dropped.
  defp bind_recovery_login(conn, jti) do
    if conn.private[@recovery_earned] == true,
      do: put_session(conn, @recovery_key, jti),
      else: delete_session(conn, @recovery_key)
  end

  defp put_second_factor(marker, true),
    do: Map.put(marker, "second_factor_at", System.system_time(:second))

  defp put_second_factor(marker, false), do: marker

  defp put_operator_sso(marker, true, %DateTime{} = at),
    do:
      Map.merge(marker, %{
        "provider" => "operator",
        "sso_second_factor_at" => DateTime.to_unix(at)
      })

  defp put_operator_sso(marker, true, nil), do: Map.put(marker, "provider", "operator")
  defp put_operator_sso(marker, false, _at), do: marker

  # An "sso" sign-in the operator's provider did not make is a site's own:
  # said so, so that a marker written before ADR 0125, which has no provider,
  # is told apart from it.
  defp put_site_sso(%{"method" => "sso"} = marker, "sso"),
    do: Map.put_new(marker, "provider", "site")

  defp put_site_sso(marker, _method), do: marker

  @doc """
  The marker of the session `source` carries — a conn, or a session map as a
  LiveView's `mount/3` receives it — or `nil` when it has none that belongs to
  its current token.
  """
  @spec read(Plug.Conn.t() | map()) :: t() | nil
  def read(%Plug.Conn{} = conn), do: read(get_session(conn))

  def read(%{} = session) do
    with %{"jti" => jti, "method" => method} when is_binary(method) <- Map.get(session, @key),
         %{"jti" => ^jti} = claims <- claims(Map.get(session, "user_token")) do
      marker = Map.get(session, @key)

      %{
        method: method,
        provider: provider(marker["provider"]),
        signed_in_at: from_unix(claims["iat"]),
        second_factor_at: from_unix(marker["second_factor_at"]),
        sso_second_factor_at: from_unix(marker["sso_second_factor_at"])
      }
    else
      _stale_or_absent -> nil
    end
  end

  def read(_session), do: nil

  @doc """
  The session a LiveView was mounted from, as
  `KilnCMS.Accounts.EnrolmentProof` reads it (#2247): the jti of its token, and
  how and when it signed in. `method` and `signed_in_at` are `nil` when the
  marker is stale or absent, which the proof reads as the weakest case.
  """
  #
  # `provider` says whether the operator's provider signed it in, and
  # `provider_second_step?` whether that provider's second step stood in for
  # Kiln's own prompt (ADR 0125).
  @spec enrolment_session(map()) :: KilnCMS.Accounts.EnrolmentProof.session()
  def enrolment_session(%{} = session) do
    jti =
      case claims(Map.get(session, "user_token")) do
        %{"jti" => jti} when is_binary(jti) -> jti
        _no_token -> nil
      end

    case read(session) do
      %{method: method, provider: provider, signed_in_at: at} = marker ->
        %{
          jti: jti,
          method: method,
          provider: provider,
          signed_in_at: at,
          provider_second_step?: provider_second_step?(marker)
        }

      nil ->
        %{jti: jti, method: nil, provider: nil, signed_in_at: nil, provider_second_step?: false}
    end
  end

  defp provider_second_step?(%{sso_second_factor_at: %DateTime{}, second_factor_at: nil}),
    do: true

  defp provider_second_step?(_marker), do: false

  # The session's own token, so peeking it is safe: the session cookie is
  # signed and the token was put there by the server. `Jwt.peek/1` raises on a
  # malformed token rather than answering, and a session that cannot be read
  # is simply unmarked.
  defp claims(token) when is_binary(token) do
    case AshAuthentication.Jwt.peek(token) do
      {:ok, %{} = claims} -> claims
      _ -> nil
    end
  rescue
    _malformed -> nil
  end

  defp claims(_token), do: nil

  defp provider(provider) when provider in ["operator", "site"], do: provider
  defp provider(_none), do: nil

  defp from_unix(seconds) when is_integer(seconds) do
    case DateTime.from_unix(seconds) do
      {:ok, at} -> at
      _ -> nil
    end
  end

  defp from_unix(_seconds), do: nil
end
