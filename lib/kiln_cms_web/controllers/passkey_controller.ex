defmodule KilnCMSWeb.PasskeyController do
  @moduledoc """
  The anonymous half of passkey sign-in (#331) — a two-step JSON ceremony
  driven by progressive-enhancement JS on `/sign-in`
  (`assets/js/passkeys.js`):

    1. `POST /auth/passkey/options` mints a WebAuthn authentication challenge,
       parks it in the (encrypted) session, and returns the
       `navigator.credentials.get` options.
    2. `POST /auth/passkey/verify` consumes the parked challenge, verifies the
       assertion (`KilnCMS.Accounts.WebAuthn.authenticate/2`), establishes the
       session, and returns the redirect target.

  Runs behind the `:browser_auth` pipeline: CSRF-protected (the JS sends the
  page's csrf-token) and under the same tight per-IP `:auth` rate limit as
  every credential endpoint.

  A verified passkey completes sign-in on its own — no TOTP diversion. Every
  Kiln passkey is registered *and* asserted with user verification required,
  so the ceremony already proves possession + PIN/biometric (the same
  two-factor bar the TOTP flow enforces).

  This is the *anonymous* ceremony. A passkey used as the second factor after
  a password (#2247) is a different one, at `/sign-in/verify/passkey` in
  `KilnCMSWeb.TwoFactorController`, with its own session key and its own
  challenges: a nonce parked here is never accepted there, nor the reverse.
  """
  use KilnCMSWeb, :controller

  alias KilnCMS.Accounts.WebAuthn

  @challenge_key :passkey_challenge_nonce

  def options(conn, _params) do
    challenge = WebAuthn.authentication_challenge()

    # The challenge itself parks SERVER-side (single-use — consumed atomically
    # by `take_challenge/1`); the session carries only an opaque nonce, so
    # replaying a captured request/cookie pair cannot re-verify the ceremony.
    conn
    |> put_session(@challenge_key, WebAuthn.stash_challenge(challenge))
    |> json(%{publicKey: WebAuthn.authentication_options(challenge)})
  end

  def verify(conn, params) do
    nonce = get_session(conn, @challenge_key)
    conn = delete_session(conn, @challenge_key)

    with %Wax.Challenge{} = challenge <- WebAuthn.take_challenge(nonce),
         {:ok, user} <-
           WebAuthn.authenticate(challenge, params, KilnCMS.Security.AuthEvents.context(conn)) do
      return_to = KilnCMSWeb.AuthController.sign_in_destination(conn, user)
      KilnCMS.Security.AuthEvents.signed_in(conn, user, "passkey")

      conn
      |> delete_session(:return_to)
      |> AshAuthentication.Plug.Helpers.store_in_session(user)
      # A user-verified passkey is both factors at once, so the session is
      # marked as having passed the second (#2247). After the store: the marker
      # is keyed to the token just stored.
      |> KilnCMSWeb.SignInMarker.put("passkey", second_factor?: true)
      # Not through `establish_session/5`, so the known-device cookie is
      # written here too.
      |> KilnCMSWeb.KnownDeviceCookie.put(user)
      # This ceremony establishes its session without going through
      # `complete_sign_in/3`, so it has to key the socket itself (#675).
      |> KilnCMSWeb.AuthController.put_live_socket_id(user)
      |> put_flash(:info, gettext("Signed in with a passkey."))
      |> json(%{redirect_to: return_to})
    else
      # One generic failure: don't leak whether the credential exists, failed
      # verification, or arrived without a parked challenge.
      _ ->
        conn
        |> put_status(401)
        |> json(%{error: gettext("Passkey sign-in failed. Try another method.")})
    end
  end
end
