defmodule KilnCMSWeb.AuthController do
  use KilnCMSWeb, :controller
  use AshAuthentication.Phoenix.Controller

  alias KilnCMS.Accounts
  alias KilnCMS.Accounts.Errors.AlreadyRegistered
  alias KilnCMS.Accounts.Errors.ChallengeRequired
  alias KilnCMS.Accounts.Errors.PasswordResetRequired
  alias KilnCMS.Accounts.Errors.RegistrationRefused
  alias KilnCMS.Accounts.PasswordNotice
  alias KilnCMS.Accounts.PendingSignIn
  alias KilnCMS.Accounts.SessionEviction
  alias KilnCMS.Security.AuthEvents
  alias KilnCMSWeb.ChallengeComponents
  alias KilnCMSWeb.KnownDeviceCookie
  alias KilnCMSWeb.SafeRedirect
  alias KilnCMSWeb.SecondFactorStepUp
  alias KilnCMSWeb.SignInMarker

  # Same flag the session cookie rides, for the same reason: `__Host-` is only
  # honoured alongside `Secure`, and dev/test/e2e serve over plain HTTP.
  @secure_cookies Application.compile_env(:kiln_cms, :secure_session_cookie, false)
  @remember_me_cookie KilnCMSWeb.SessionCookie.remember_me_key(@secure_cookies)

  # Registering is not signing in, whether the address was new or already had
  # an account (#2255): either way the answer is the same sentence, and the
  # account's owner learns the rest from their inbox.
  def success(conn, {:password, :register}, _user, _token), do: registration_requested(conn)

  # The no-JavaScript fallback of the reset form on `/reset`. The request has
  # no user to hand over (`success/4` gets nil), and the answer must not say
  # whether the address has an account: the form's own sentence, whatever
  # happened.
  def success(conn, {:password, :reset_request}, _user, _token), do: reset_requested(conn)

  # The no-JavaScript fallback of the magic-link form on `/sign-in` (#2684), on
  # the same terms as the reset request above: no user, and one answer whether
  # or not the address has an account.
  def success(conn, {:magic_link, :request}, _user, _token), do: magic_link_requested(conn)

  def success(conn, activity, user, token) do
    # A new sign-in starts without the previous one's recovery-code waiver
    # (#786): it was earned by that account's recovery code, and the code
    # prompt sets it again for this one if a recovery code answers it.
    conn =
      conn
      |> delete_session("totp_recovery_login")
      |> delete_session(:sign_in_provider)
      |> carry_password_notice(activity, user)

    # If the account owes a second factor, the first factor alone must not grant
    # a session: stash a signed, expiring pending token (carrying the first-factor
    # auth token, already minted + stored) and divert to the prompt. Who owes
    # one is `SecondFactorStepUp`'s decision, shared with the headless door.
    # Everything else completes the sign-in immediately.
    case conn |> SecondFactorStepUp.decide(user) |> provider_second_step(activity, user) do
      {:provider_second_step, at} ->
        # The operator's provider vouched for a second step there, recently
        # enough (ADR 0125): it stands in for the prompt, and for nothing else.
        complete_sign_in(
          conn,
          Ash.Resource.put_metadata(user, :second_factor_method, :sso),
          message_for(activity),
          AuthEvents.method(activity),
          operator_sso?: true,
          sso_second_factor_at: at
        )

      :prompt ->
        # Read before withholding: deleting a cookie *adds* a `resp_cookies`
        # entry, so the check has to happen first.
        remember_me? = remember_me_pending?(conn)

        conn
        |> withhold_remember_me()
        |> put_session(
          :pending_2fa,
          PendingSignIn.mint_and_hold(:session, conn, user,
            token: token,
            remember_me?: remember_me?
          )
        )
        # How the first factor was passed, for the sign-in event the code
        # prompt completes (#2241).
        |> put_session(:sign_in_method, AuthEvents.method(activity))
        # And which provider, so the session the prompt completes still says
        # the operator's signed it in (ADR 0125).
        |> then(
          &if operator_sso?(activity),
            do: put_session(&1, :sign_in_provider, "operator"),
            else: &1
        )
        |> redirect(to: ~p"/sign-in/verify")

      {:refuse, :restore_held} ->
        refuse_held(conn, activity, user, token)

      {:refuse, reason} ->
        refuse_first_factor(conn, user, token, reason)

      :none ->
        complete_sign_in(conn, user, message_for(activity), AuthEvents.method(activity),
          operator_sso?: operator_sso?(activity)
        )
    end
  end

  # Only a prompt is replaced, and only for the operator's own provider (the
  # `:sso` strategy), whose `RegisterWithSso` alone stamps the verdict it read
  # from this sign-in's verified ID token. Every refusal, a site's own provider
  # and every other first factor go on as before.
  defp provider_second_step(:prompt, {:sso, _phase}, user) do
    case Ash.Resource.get_metadata(user, :sso_second_factor_at) do
      %DateTime{} = at -> {:provider_second_step, at}
      _none -> :prompt
    end
  end

  defp provider_second_step(decision, _activity, _user), do: decision

  defp operator_sso?({:sso, _phase}), do: true
  defp operator_sso?(_activity), do: false

  # A passkey-only account its site holds (#2247), on a host where the
  # passkey cannot run: the password alone must not sign it in, and there is
  # no prompt here it could pass. So the first factor is worth nothing on this
  # host. The token it minted is revoked rather than left stored and unheld,
  # the remember-me cookie the dispatcher already wrote is withdrawn, and the
  # session is not touched. Revocation failing is logged and refused anyway:
  # the token was never handed to anyone.
  defp refuse_first_factor(conn, user, token, :passkey_host) do
    revoke_first_factor(token)

    AuthEvents.second_factor_required(
      AuthEvents.context(conn),
      user,
      "browser",
      "passkey_host"
    )

    conn
    |> withhold_remember_me()
    |> put_flash(
      :error,
      gettext(
        "Your account's second factor is a passkey, which works at %{host}. " <>
          "Sign in there, or add an authenticator app.",
        host: URI.parse(KilnCMSWeb.Endpoint.url()).host
      )
    )
    |> redirect(to: ~p"/sign-in")
  end

  # An account held after a restore (`KilnCMS.Accounts.RestoreHold`). A
  # backstop: every first factor refuses a held account before it mints a
  # token, so this is reached only through a door that missed it. The token is
  # revoked and the remember-me cookie withdrawn, as above; only someone who
  # passed the first factor learns why.
  defp refuse_held(conn, activity, user, token) do
    revoke_first_factor(token)

    AuthEvents.sign_in_failed(
      AuthEvents.context(conn),
      to_string(user.email),
      AuthEvents.method(activity),
      "restore_held"
    )

    conn
    |> withhold_remember_me()
    |> put_flash(
      :error,
      gettext("This account can't sign in until an administrator approves it.")
    )
    |> redirect(to: ~p"/sign-in")
  end

  @doc false
  # Shared with `KilnCMSWeb.ApiAuthController`, whose refusals revoke the same
  # way; the sign-in breach check (#2407) revokes through the same function.
  @spec revoke_first_factor(String.t() | nil) :: :ok
  defdelegate revoke_first_factor(token), to: KilnCMS.Accounts.Sessions

  # The "breached password" note left by a register or reset (#2240), or by a
  # sign-in an administrator's site checks under `:warn` (#2407), is taken
  # only at a *password* sign-in (register, reset, sign-in, sign-in with
  # token), never at a magic link or any other method. It rides the session
  # to wherever the sign-in completes: straight away below, or after the
  # second factor in `TwoFactorController`.
  #
  # A `:set` note is stored as `true`, the value the session carried before
  # there were kinds, so a node still running the previous release reads it
  # during a rolling deploy; a `:sign_in` note is a string that node ignores.
  defp carry_password_notice(conn, {:password, _phase}, user) do
    # Always drop any earlier marker first: one left by another account that
    # abandoned its second-factor prompt must not surface for this one.
    conn = delete_session(conn, :password_breach_notice)

    case PasswordNotice.take(user.id) do
      :set -> put_session(conn, :password_breach_notice, true)
      :sign_in -> put_session(conn, :password_breach_notice, "sign_in")
      false -> conn
    end
  end

  # Any other method: drop a leftover from an abandoned password attempt, so a
  # later magic-link + second-factor sign-in cannot surface it.
  defp carry_password_notice(conn, _activity, _user),
    do: delete_session(conn, :password_breach_notice)

  # A remember-me cookie is a *complete* sign-in in a cookie: the read plug hands
  # it to `store_in_session/2` directly, which never passes through this module
  # and so never reaches the diversion above. AshAuthentication writes it in
  # `Plug.Dispatcher` **before** calling `success/4`, so by the time we know the
  # account has a second factor the cookie is already on the response — issued to
  # someone who has proved only the first factor.
  #
  # Left alone, that is not a weakened second factor, it is no second factor at
  # all: tick the box, abandon the code prompt, and the resulting cookie signs
  # you in for thirty days without one. So the cookie is withdrawn here and the
  # *intent* is carried across the prompt instead; `KilnCMSWeb.TwoFactorController`
  # issues it once the code verifies. See #699 and #714.
  defp withhold_remember_me(conn) do
    if remember_me_pending?(conn) do
      delete_remember_me_cookie(conn, to_string(@remember_me_cookie))
    else
      conn
    end
  end

  # A remember-me cookie carrying an actual value on the response, i.e. one the
  # dispatcher just issued — as opposed to the empty, expired one a deletion
  # leaves behind.
  defp remember_me_pending?(conn) do
    case conn.resp_cookies[to_string(@remember_me_cookie)] do
      %{value: value} when is_binary(value) and value != "" -> true
      _ -> false
    end
  end

  @doc """
  Issues the remember-me cookie for a sign-in that has completed *every* factor.

  Called by `KilnCMSWeb.TwoFactorController` once a code verifies, because
  AshAuthentication issues the cookie at the first factor and this is the only
  point at which a 2FA account has actually signed in. Minting a fresh token
  rather than stashing the withheld one keeps a thirty-day credential out of the
  five-minute pending blob entirely.

  Best-effort: a sign-in that has already succeeded must not fail because a
  convenience cookie could not be minted.
  """
  @spec put_remember_me(Plug.Conn.t(), Accounts.User.t()) :: Plug.Conn.t()
  def put_remember_me(conn, user) do
    strategy = AshAuthentication.Info.strategy!(Accounts.User, :remember_me)

    case AshAuthentication.Jwt.token_for_user(user, %{"purpose" => "remember_me"},
           purpose: :remember_me,
           token_lifetime: strategy.token_lifetime
         ) do
      {:ok, token, _claims} ->
        put_remember_me_cookie(conn, to_string(@remember_me_cookie), %{
          token: token,
          max_age: AshAuthentication.Utils.lifetime_to_seconds(strategy.token_lifetime)
        })

      _error ->
        conn
    end
  end

  @doc """
  Establish the session for `user` and redirect to their destination. Shared by
  the no-2FA path here and by `TwoFactorController` once the code is verified.
  """
  def complete_sign_in(conn, user, message),
    do: complete_sign_in(conn, user, message, get_session(conn, :sign_in_method) || "password")

  @doc """
  `complete_sign_in/3` for a caller that knows how the sign-in was made. Records
  the `:sign_in` security event (#2241) with `method`: this is where every
  password, magic-link, SSO and post-second-factor sign-in completes.

  Marks the session with how it signed in (`KilnCMSWeb.SignInMarker`, #2247).
  Options:

    * `:second_factor?` — a second factor was verified for this sign-in (the
      code prompt or the passkey step-up);
    * `:operator_sso?`, `:sso_second_factor_at` — the operator's provider
      signed it in, and when it vouched for a second step that stood in for
      Kiln's (`KilnCMSWeb.SignInMarker.put/3`).
  """
  def complete_sign_in(conn, user, message, method, opts \\ []) do
    {conn, return_to} = establish_session(conn, user, message, method, opts)
    # A local path, or the main host's setup page for an account a site host
    # holds (`KilnCMSWeb.SecondFactorGate.setup_location/3`).
    redirect(conn, KilnCMSWeb.SecondFactorGate.redirect_opts(return_to))
  end

  @doc """
  Everything `complete_sign_in/5` does but the redirect: returns the conn with
  the session established and where to send the user. For a door that answers
  JSON and lets its script follow (the passkey step-up, #2247).
  """
  @spec establish_session(Plug.Conn.t(), Accounts.User.t(), String.t(), String.t(), keyword()) ::
          {Plug.Conn.t(), String.t()}
  def establish_session(conn, user, message, method, opts \\ []) do
    return_to = sign_in_destination(conn, user)
    notice = notice_kind(get_session(conn, :password_breach_notice))
    # Parked beside `:pending_2fa` when the operator's provider's sign-in
    # stopped at the prompt; read before it is cleared.
    provider = get_session(conn, :sign_in_provider)

    AuthEvents.signed_in(conn, user, method)

    conn =
      conn
      |> delete_session(:sign_in_method)
      |> delete_session(:sign_in_provider)
      |> delete_session(:return_to)
      |> delete_session(:password_breach_notice)
      |> delete_session(:pending_2fa)
      |> store_in_session(user)
      # After the store: the marker is keyed to the token just stored.
      |> SignInMarker.put(
        method,
        opts
        |> Keyword.take([:second_factor?, :operator_sso?, :sso_second_factor_at])
        |> Keyword.put_new(:operator_sso?, provider == "operator")
      )
      # Every factor is passed here, so this browser has now signed in to
      # this account; a first factor still waiting for its second never
      # reaches this function.
      |> KnownDeviceCookie.put(user)
      |> put_live_socket_id(user)
      # If your resource has a different name, update the assign name here (i.e :current_admin)
      |> assign(:current_user, user)
      |> put_flash(:info, message)
      |> flash_password_notice(notice)

    {conn, return_to}
  end

  # What a session's notice marker says: `true` (from this release or the
  # previous one) is a `:set` note, `"sign_in"` a `:sign_in` one (#2407).
  defp notice_kind(true), do: :set
  defp notice_kind("sign_in"), do: :sign_in
  defp notice_kind(_none), do: nil

  # `:error`, not `:info`: the info flash dismisses itself, and this is a
  # nudge to act on.
  defp flash_password_notice(conn, nil), do: conn

  defp flash_password_notice(conn, kind),
    do: put_flash(conn, :error, PasswordNotice.message(kind))

  @doc """
  Key this session's LiveView socket to its user, so it can be dropped (#675).

  LiveView sockets are disconnected by broadcasting on the session's
  `live_socket_id`, and nothing was setting one — so `/live` could not be
  disconnected at all, and a demoted or deleted editor kept every mounted view
  until they closed the tab.

  Keyed on the user rather than on the session, so one broadcast reaches every
  session they have open, on the same topic every other socket listens on.
  Public because the passkey ceremony establishes its session without passing
  through `complete_sign_in/3` — the one place that would otherwise have been
  missed.
  """
  @spec put_live_socket_id(Plug.Conn.t(), KilnCMS.Accounts.User.t()) :: Plug.Conn.t()
  def put_live_socket_id(conn, user),
    do: put_session(conn, :live_socket_id, KilnCMS.Accounts.SessionEviction.topic(user.id))

  @doc """
  Where this user lands after signing in (#157): editors/admins default to the
  console overview, viewers to their account page, and the console page they
  were sent to sign in from (`KilnCMSWeb.Plugs.ReturnTo`, the session's
  `:return_to`, safe-listed to local paths) wins. Shared by every sign-in
  completion — the redirecting flows here and the JSON passkey ceremony
  (`PasskeyController`) — so the landing rules can't drift per method.
  """
  #
  # An account its site holds for a second factor it has not set up goes to
  # set one up first, with this destination as where to continue (#2247):
  # `KilnCMSWeb.SecondFactorGate.sign_in_destination/3`, which also records
  # the hold, once per sign-in, because this runs once per sign-in.
  def sign_in_destination(conn, user) do
    # A reader lands on their own account page (#337 Phase 2), not the site root
    # — `/` is a dead end for someone who just signed in to manage a membership.
    default =
      if KilnCMS.Accounts.RoleGrant.effective_role(user) in [:editor, :admin],
        do: ~p"/editor/overview",
        else: ~p"/account"

    destination = SafeRedirect.local_path(get_session(conn, :return_to), default)
    KilnCMSWeb.SecondFactorGate.sign_in_destination(conn, user, destination)
  end

  @doc """
  Writes the remember-me cookie with the attributes its `__Host-` name requires
  (#699).

  Overrides AshAuthentication's default writer, which hardcodes
  `secure: Mix.env() != :dev` and leaves the name unprefixed — the exact shape
  #686 closed for the session cookie, on a credential that is strictly better
  for an attacker: thirty days rather than a browser session, and it signs in a
  visitor who has no session at all.

  The attributes come from `KilnCMSWeb.SessionCookie.remember_me_options/1` so
  the production shape is constructible, and therefore assertable, from a
  non-production build — the same seam `options/1` gives the session cookie.
  """
  @impl true
  def put_remember_me_cookie(conn, cookie_name, %{token: token, max_age: max_age}) do
    opts =
      Keyword.put(
        KilnCMSWeb.SessionCookie.remember_me_options(@secure_cookies),
        :max_age,
        max_age
      )

    Plug.Conn.put_resp_cookie(conn, cookie_name, token, opts)
  end

  @doc """
  Clears the remember-me cookie on sign-out.

  The attributes have to match what `put_remember_me_cookie/3` wrote or the
  browser keeps the old cookie and the "signed out" user is signed straight back
  in on their next page load, so both come from the same place.

  In production the library's own deleter would in fact be equivalent — Plug
  defaults `path` to `"/"` and adds `Secure` on an HTTPS conn — so what this
  earns is the *test* and *dev* case, where the dep compiles
  `Mix.env() != :dev` to `true` and would emit a `Secure` deletion over plain
  HTTP, and the guarantee that the two sides cannot drift apart later.
  """
  @impl true
  def delete_remember_me_cookie(conn, cookie_name) do
    Plug.Conn.delete_resp_cookie(
      conn,
      cookie_name,
      KilnCMSWeb.SessionCookie.remember_me_options(@secure_cookies)
    )
  end

  defp message_for({:confirm_new_user, :confirm}),
    do: gettext("Your email address has now been confirmed")

  defp message_for({:password, :reset}), do: gettext("Your password has successfully been reset")
  defp message_for(_activity), do: gettext("You are now signed in")

  def failure(conn, {:password, phase} = activity, reason) when phase in [:sign_in, :register] do
    cond do
      phase == :sign_in and PasswordResetRequired.find(reason) ->
        password_reset_required(conn)

      challenge = ChallengeRequired.find(reason) ->
        challenge_required(conn, phase, challenge)

      phase == :register and AlreadyRegistered.in?(reason) ->
        registration_requested(conn)

      # The site takes no registrations. Said to anyone: the page says so
      # too, and nothing about the address was looked up.
      phase == :register and RegistrationRefused.reason(reason) == :closed ->
        conn
        |> put_flash(:error, gettext("Registration is closed on this site."))
        |> redirect(to: ~p"/sign-in")

      true ->
        rejected(conn, activity, reason)
    end
  end

  # A confirmation asks for the sign-up password as well as the link (#2594).
  # A wrong or missing password goes back to the page the link opened, with
  # the link's token, which a refused confirmation does not use up. Only a
  # token that checked out reaches the password check (`Actions.confirm`
  # verifies it before the action runs), so a made-up or spent one still lands
  # on sign-in like any other refusal: this tells the holder of a valid link,
  # and no one else, that the password was wrong.
  #
  # A site that closed registration since the account signed up refuses the
  # confirmation too (`Changes.RefuseClosedConfirmation`), after the token
  # and password checked out, so only the applicant is told.
  def failure(conn, {:confirm_new_user, :confirm} = activity, reason) do
    closed? = RegistrationRefused.reason(reason) == :closed

    case {password_refused?(reason), confirm_token(conn.params)} do
      _closed when closed? ->
        registration_closed(conn)

      {true, token} when is_binary(token) ->
        conn
        |> put_flash(
          :error,
          gettext(
            "That isn't the password this account was signed up with. " <>
              "Try again, or reset the password instead."
          )
        )
        |> redirect(to: ~p"/confirm_new_user/#{token}")

      _other ->
        rejected(conn, activity, reason)
    end
  end

  # A refused reset request answers like an accepted one, for the same reason.
  def failure(conn, {:password, :reset_request}, _reason), do: reset_requested(conn)

  # And a refused magic-link request (#2684). A known address can fail where an
  # unknown one cannot (its link failed to mint or send), so answering
  # "Incorrect email or password" here would say which addresses have an
  # account. The refusal goes to the log by its kind only, since the reason can
  # carry the address, and at `:info`: anyone can cause one per request (a
  # blank address, the per-client budget), so `:warning` would bury real ones.
  def failure(conn, {:magic_link, :request}, reason) do
    require Logger
    Logger.info("Magic-link request refused: #{inspect(error_kind(reason))}")
    magic_link_requested(conn)
  end

  # A reset finished on an unconfirmed account whose site has closed
  # registration: it would confirm the account, so it is refused. The reset
  # token was valid, so only its holder is told.
  def failure(conn, {:password, :reset} = activity, reason) do
    if RegistrationRefused.reason(reason) == :closed,
      do: registration_closed(conn),
      else: rejected(conn, activity, reason)
  end

  # A magic link followed to an unconfirmed account whose site has closed
  # registration: the takeover that would confirm it is refused, and the
  # sign-in with it. The link was valid, so only its holder is told.
  def failure(conn, {:magic_link, :sign_in} = activity, reason) do
    if RegistrationRefused.reason(reason) == :closed,
      do: registration_closed(conn),
      else: rejected(conn, activity, reason)
  end

  def failure(conn, activity, reason), do: rejected(conn, activity, reason)

  defp password_refused?(%AshAuthentication.Errors.AuthenticationFailed{field: :password}),
    do: true

  defp password_refused?(%Ash.Error.Changes.Required{field: :password}), do: true

  defp password_refused?(%{errors: errors}) when is_list(errors),
    do: Enum.any?(errors, &password_refused?/1)

  defp password_refused?(%{caused_by: cause}) when is_map(cause), do: password_refused?(cause)
  defp password_refused?(_other), do: false

  # An error's kind and its inner errors' kinds, and nothing they carry.
  defp error_kind(%{__struct__: kind, errors: errors}) when is_list(errors),
    do: {kind, Enum.map(errors, &error_kind/1)}

  defp error_kind(%{__struct__: kind, caused_by: cause}) when is_map(cause),
    do: {kind, error_kind(cause)}

  defp error_kind(%{__struct__: kind}), do: kind
  defp error_kind(_other), do: :unknown

  defp confirm_token(%{"user" => %{"confirm" => token}}) when is_binary(token), do: token
  defp confirm_token(%{"confirm" => token}) when is_binary(token), do: token
  defp confirm_token(_params), do: nil

  # The form POST behind the sign-in and registration pages was refused for
  # want of a human-verification challenge (#2249). Back to the page it came
  # from with `?challenge=1`, which draws the widget from the first render, and
  # the refusal's reason in the flash. Never "Incorrect email or password": the
  # password was not checked, and saying it was wrong would send a user with
  # the right one to retype it into a form that is asking for something else.
  defp challenge_required(conn, phase, %ChallengeRequired{reason: reason}) do
    action = if phase == :register, do: :register, else: :sign_in
    path = if phase == :register, do: ~p"/register?challenge=1", else: ~p"/sign-in?challenge=1"

    conn
    |> put_flash(:error, ChallengeComponents.reason_text(reason, action))
    |> redirect(to: path)
  end

  @doc """
  The flash for an administrator's sign-in refused for a breached password
  (#2407), shown on `/reset` by both browser doors: this controller's direct
  POST and the sign-in form (`KilnCMSWeb.AuthSignInForm`).
  """
  @spec password_reset_required_message() :: String.t()
  def password_reset_required_message do
    gettext(
      "Your password appears in a known data breach, so it can't be used to sign in as an " <>
        "administrator. We've emailed you a link to choose a new one. If it doesn't arrive, " <>
        "request one below."
    )
  end

  # The password was right but is in a breach a site the account administers
  # blocks at sign-in (#2407): no session was made, and the reset mail is on
  # its way. Not "Incorrect email or password", which would send someone with
  # the right password to retype it.
  defp password_reset_required(conn) do
    conn
    |> put_flash(:error, password_reset_required_message())
    |> redirect(to: ~p"/reset")
  end

  # The sentence `KilnCMSWeb.AuthOverrides` sets as the reset form's
  # `reset_flash_text`, so both doors to `/reset` answer alike.
  defp reset_requested(conn) do
    conn
    |> put_flash(
      :info,
      gettext(
        "If this user exists in our system, you will be contacted with password reset instructions shortly."
      )
    )
    |> redirect(to: ~p"/sign-in")
  end

  # The sentence `KilnCMSWeb.AuthOverrides` sets as the magic-link form's
  # `request_flash_text`, so both doors answer alike (#2684).
  defp magic_link_requested(conn) do
    conn
    |> put_flash(
      :info,
      gettext(
        "If this user exists in our database, you will be contacted with a sign-in link shortly."
      )
    )
    |> redirect(to: ~p"/sign-in")
  end

  defp registration_closed(conn) do
    conn
    |> put_flash(
      :error,
      gettext(
        "Registration is closed on the site this account signed up on, so its email address " <>
          "can't be confirmed. Ask an administrator of the site for an invitation."
      )
    )
    |> redirect(to: ~p"/sign-in")
  end

  defp registration_requested(conn) do
    conn
    |> put_flash(
      :info,
      gettext("Check your email - we have sent instructions for what to do next.")
    )
    |> redirect(to: ~p"/sign-in")
  end

  defp rejected(conn, activity, reason) do
    message =
      case {activity, reason} do
        {_,
         %AshAuthentication.Errors.AuthenticationFailed{
           caused_by: %Ash.Error.Forbidden{
             errors: [%AshAuthentication.Errors.CannotConfirmUnconfirmedUser{}]
           }
         }} ->
          gettext(
            "You have already signed in another way, but have not confirmed your account. " <>
              "You can confirm your account using the link we sent to you, or by resetting your password."
          )

        {_,
         %AshAuthentication.Errors.AuthenticationFailed{
           caused_by: %AshAuthentication.Errors.ConfirmationRequired{}
         }} ->
          gettext(
            "An account with this email already exists. We've sent a link to that " <>
              "address - confirm it to finish linking this provider to your account."
          )

        # An OAuth redirect flow involves no password — "incorrect password"
        # would mislead users and mask operator misconfiguration (missing
        # OIDC_* secrets). Detail goes to the log, not the public flash.
        {{:sso, _phase}, reason} ->
          require Logger
          Logger.warning("SSO sign-in failed: #{inspect(reason)}")

          gettext(
            "Single sign-on failed — the identity couldn't be verified or linked. " <>
              "Try again, or contact an administrator."
          )

        _ ->
          gettext("Incorrect email or password")
      end

    conn
    |> put_flash(:error, message)
    |> redirect(to: ~p"/sign-in")
  end

  @impl true
  def sign_out(conn, _params) do
    # Read before `clear_session/2` empties the session (#2490).
    jti = KilnCMS.Accounts.Token.peeked_jti(get_session(conn, "user_token"))

    conn
    |> clear_session(:kiln_cms)
    |> evict_signed_out(jti)
    # `clear_session/2` already deletes the remember-me cookie — but through the
    # *library's* writer, whose attributes are not the ones we wrote it with
    # (`secure: Mix.env() != :dev`, no explicit `path`). A browser only replaces
    # a cookie whose name, domain and path all match, so re-deleting it through
    # our own override is what makes sign-out actually stick. Getting this wrong
    # would sign the user straight back in on their next page load, for thirty
    # days, with no session needed — `sign_in_with_remember_me` runs ahead of
    # `load_from_session`.
    |> delete_remember_me_cookie(to_string(@remember_me_cookie))
    |> put_flash(:info, gettext("You are now signed out"))
    # Never the session's `:return_to`: that is a console page to go to after
    # signing IN, which would only send this visitor back to `/sign-in`.
    |> redirect(to: ~p"/")
  end

  # `clear_session/2` revokes the session's token but tells nobody, so this
  # session's other tabs and its collab and GraphQL sockets stayed open on the
  # strength of having connected (#2490). Evicted after the revocation, so
  # their reconnects find the token revoked.
  defp evict_signed_out(conn, jti) when is_binary(jti) do
    SessionEviction.disconnect_sockets(jti, :signed_out)
    conn
  end

  defp evict_signed_out(conn, _no_session), do: conn
end
