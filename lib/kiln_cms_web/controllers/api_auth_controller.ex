defmodule KilnCMSWeb.ApiAuthController do
  @moduledoc """
  Headless sign-in for API clients (issue #37).

  The browser auth flow (`KilnCMSWeb.AuthController`) is session-based and
  redirects, which is no use to a server-to-server consumer. This controller
  exchanges email + password for the AshAuthentication user **JWT**, returned as
  JSON, for use as `Authorization: Bearer <token>` against the JSON:API
  (`/api/json`) and GraphQL (`/gql`) surfaces.

  Mounted at `POST /api/auth/sign_in` behind the tight `:auth` rate-limit bucket
  (anti credential-stuffing). Failures return a generic 401 — they never reveal
  whether the email exists or the password was wrong.

  ## Two-factor accounts finish at a second step (#726)

  A password alone used to return a full JWT here even for an account with TOTP
  enabled, while the browser flow diverted to `/sign-in/verify`. That made the
  second factor optional in practice rather than in policy: an attacker holding a
  stuffed password had no need to grind six digits at the prompt #714 bounds,
  because there was a door next to it that did not ask. Every mitigation on the
  second factor is worth what the weakest path that skips it is worth.

  So the headless flow now mirrors the browser one:

    1. `POST /api/auth/sign_in` with correct credentials for a 2FA account
       answers **200** `{"two_factor_required": true, "pending_token": …}`
       instead of **201** with a token. **No JWT is returned.**
    2. `POST /api/auth/sign_in/verify` exchanges that pending token plus a TOTP
       or recovery code for the **201** the first step used to give.

  An account *without* a second factor is unchanged — one call, 201, token.

  "Returned", not "issued": `Strategy.action/4` mints and — because `User` sets
  `store_all_tokens?` — *stores* the first-factor JWT before this controller
  gets to look at `totp_enabled?`. What the second factor withholds is the
  caller's access to it. Since #742 it also withholds its *use*:
  `PendingSignIn.mint_and_hold/4` parks the stored row off the purpose authentication
  requires, and `claim/1` puts it back once the code lands, so an abandoned
  exchange leaves an inert row that expires with the step rather than a live
  credential nobody holds.

  The blob itself is `KilnCMS.Accounts.PendingSignIn`'s business — encrypted
  rather than signed because it carries that JWT, and single-use so a captured
  verify request cannot be replayed. Its moduledoc has the reasoning.

  ## The second step shares the second factor's budget

  Every submitted code is charged `AccountThrottle.consume_second_factor/1`,
  keyed on the account named by the pending token — the same bucket
  `KilnCMSWeb.TwoFactorController` charges, deliberately, so the six-digit space
  is bounded across *both* surfaces rather than per-surface. A budget an attacker
  can double by alternating endpoints is not a budget.

  Charged **before** the code is checked, for the reason `AccountThrottle`'s
  moduledoc gives about check-then-count, and refunded on a verified code.

  ## What the responses do and do not reveal

  `two_factor_required` tells the caller that this account has a second factor —
  but only *after* they have supplied the correct password, which the browser
  flow discloses just as plainly by redirecting to the code prompt. Before that
  point every refusal here is still the same generic 401.

  Past the password the refusals are specific — an expired pending token, a wrong
  code and a spent budget each say so — because at that point the account is
  known to whoever is asking (they hold a token naming it), so hiding the
  difference buys nothing and costs a legitimate client, which would have to
  guess whether to retry the code or restart the exchange. Each carries a stable
  `code` for exactly that decision.

  ## Passkeys are not a bypass

  `KilnCMSWeb.PasskeyController` completes a sign-in without a TOTP diversion,
  and that is the policy rather than an oversight: every Kiln passkey is
  registered *and* asserted with user verification required, so the ceremony
  already proves possession + PIN/biometric. It is also browser-only — there is
  no headless passkey route — so it is not a second door onto this surface.
  """
  use KilnCMSWeb, :controller

  alias KilnCMS.Accounts.AccountThrottle
  alias KilnCMS.Accounts.Errors.ChallengeRequired
  alias KilnCMS.Accounts.Errors.PasswordResetRequired
  alias KilnCMS.Accounts.PendingSignIn
  alias KilnCMS.Accounts.RecoveryRequest
  alias KilnCMS.Accounts.Scoping
  alias KilnCMS.Accounts.SecondFactor
  alias KilnCMS.Accounts.TwoFactorRequirement
  alias KilnCMS.Accounts.User
  alias KilnCMS.Challenge
  alias KilnCMS.Security.AuthEvents
  alias KilnCMSWeb.ApiError

  @doc """
  Exchange `email` + `password` for a bearer token.

  Body (`application/json`): `{"email": "...", "password": "..."}`.

  Success → `201 Created {"token": "<jwt>", "user": {"id", "email", "role"}}`,
  where `role` is the caller's **effective tier on the org this request resolved
  to** (per-org since #419, so it changes with the host dialed), not the global
  `User.role` (#627).
  Or, for an account with two-factor enabled,
  `200 OK {"two_factor_required": true, "pending_token": "...", "expires_in": 300}`
  — finish at `verify/2`.

  Where the site requires a second factor of the account (#2247):

    * past the deadline with none set up — `403 second_factor_required`, with
      `meta.deadline` and `meta.setup_url`. The token the password minted is
      revoked, not returned;
    * a passkey-only account past the deadline — the same `403` with
      `meta.reason: "passkey_only"`: a passkey cannot be asserted headlessly;
    * during the grace period — the `201` gains
      `"second_factor": {"required": true, "deadline": "<ISO 8601>"}`.

  A token issued during the grace period stops working at the deadline:
  `KilnCMSWeb.Plugs.SecondFactorBearer` checks every request it makes.
  """
  def sign_in(conn, params) do
    email = params["email"]
    password = params["password"]

    with :ok <- require_params([{"email", email}, {"password", password}]),
         true <- is_binary(email) and is_binary(password),
         strategy = AshAuthentication.Info.strategy!(User, :password),
         {:ok, user} <-
           AshAuthentication.Strategy.action(
             strategy,
             :sign_in,
             %{
               "email" => email,
               "password" => password,
               "challenge_token" => challenge_token(params)
             },
             # The audit hook on the action reads the client and org from here
             # (#2241); human verification reads the door (#2249).
             context: Map.merge(AuthEvents.context(conn), Challenge.context(:api))
           ) do
      # The same decision the browser door takes (#2247). Only the
      # authenticator app diverts here: a passkey cannot be asserted
      # headlessly, so a passkey-only account its site holds is refused.
      case KilnCMSWeb.SecondFactorStepUp.decide(conn, user, surface: :api) do
        :prompt -> two_factor_required(conn, user)
        {:refuse, :headless_passkey} -> second_factor_refused(conn, user, "passkey_only")
        {:refuse, :restore_held} -> restore_held(conn, user)
        :none -> first_factor_only(conn, user)
      end
    else
      {:missing, detail} ->
        missing_params(conn, detail)

      {:error, reason} ->
        cond do
          PasswordResetRequired.find(reason) -> password_reset_required(conn)
          challenge = ChallengeRequired.find(reason) -> challenge_refused(conn, challenge)
          true -> unauthorized(conn)
        end

      # `false` from the type check: a *supplied* email or password of the
      # wrong type is a bad credential, not a missing field.
      _ ->
        unauthorized(conn)
    end
  end

  @doc """
  Ask for an account-recovery mail (#2511): a password-reset link, a magic
  sign-in link, or a link that lifts a sign-in pause.

  Body (`application/json`): `{"email": "...", "kind": "password_reset" |
  "magic_link" | "sign_in_unlock"}`.

  `202 Accepted {"status": "accepted"}` for every address — unknown, known,
  held, paused, out of mail budget — in the same body and without waiting on
  the lookup (`KilnCMS.Accounts.RecoveryRequest`). Only the mailbox learns
  whether anything was sent. `422 missing_parameters` / `invalid_kind` for input
  that names no address or no kind; those say nothing about any account.

  Redeeming stays in the browser: the mail carries the browser link, and the
  API has no route that spends one. The unlock link only opens on the site
  this request was made on, as from `/sign-in/unlock`.
  """
  def recovery(conn, params) do
    with :ok <- require_params([{"email", params["email"]}, {"kind", params["kind"]}]),
         {:ok, kind} <- recovery_kind(params["kind"]),
         :ok <- RecoveryRequest.request(kind, params["email"], AuthEvents.context(conn)) do
      conn
      |> put_status(:accepted)
      |> json(%{status: "accepted"})
    else
      {:missing, detail} ->
        missing_params(conn, detail)

      {:invalid_kind, detail} ->
        ApiError.send(conn, :unprocessable_entity, "invalid_kind", detail)

      {:error, :invalid} ->
        missing_params(conn, gettext("email must be a non-empty string"))
    end
  end

  defp recovery_kind(kind) do
    case RecoveryRequest.parse_kind(kind) do
      {:ok, kind} ->
        {:ok, kind}

      :error ->
        {:invalid_kind,
         gettext("kind must be one of %{kinds}",
           kinds: Enum.map_join(RecoveryRequest.kinds(), ", ", &Atom.to_string/1)
         )}
    end
  end

  # The password was right, but it is in a known breach and a site the account
  # administers blocks that at sign-in (#2407). No token: the one the action
  # minted is already revoked, and a reset link is on its way to the account's
  # address. Only reached with the correct password, so it tells the caller
  # nothing a 401 would have hidden from them.
  defp password_reset_required(conn) do
    ApiError.send(
      conn,
      :forbidden,
      "password_reset_required",
      gettext(
        "This account's password appears in a known data breach. A reset link has been emailed; choose a new password, then sign in again."
      )
    )
  end

  # An account held after a restore (`KilnCMS.Accounts.RestoreHold`): a
  # backstop, since the password of a held account never verifies. The token
  # the action minted is revoked, and the answer is the wrong-password one,
  # so this door adds no error code to the API.
  defp restore_held(conn, user) do
    KilnCMSWeb.AuthController.revoke_first_factor(user.__metadata__[:token])

    AuthEvents.sign_in_failed(
      AuthEvents.context(conn),
      to_string(user.email),
      "password",
      "restore_held"
    )

    unauthorized(conn)
  end

  # Only a string is a token; anything else is sent on as absent, which the
  # gate answers as "a challenge is required" when one is.
  defp challenge_token(%{"challenge_token" => token}) when is_binary(token), do: token
  defp challenge_token(_params), do: nil

  # Human verification on the headless door (#2249), reached only when the
  # operator turned `api_sign_in` on — with it off the gate never asks, and
  # these responses never occur. `meta` carries what a client needs to draw the
  # widget itself and retry with `challenge_token`. None of it depends on the
  # account: whether a challenge is required is decided from counters keyed on
  # the submitted address and the caller's own, so a known and an unknown
  # address get the same answer.
  defp challenge_refused(conn, %ChallengeRequired{reason: :unavailable}) do
    conn
    |> put_resp_header("retry-after", "30")
    |> ApiError.send(
      :service_unavailable,
      "challenge_unavailable",
      gettext("Human verification is unavailable right now. Try again shortly.")
    )
  end

  defp challenge_refused(conn, %ChallengeRequired{reason: reason}) do
    {code, detail} =
      case reason do
        :failed -> {"challenge_failed", gettext("The human-verification token was not accepted.")}
        _required -> {"challenge_required", gettext("Complete a human-verification challenge.")}
      end

    ApiError.send(conn, :unauthorized, code, detail, meta: challenge_meta())
  end

  defp challenge_meta do
    case Challenge.widget(Challenge.config(), :sign_in) do
      %{} = widget -> Challenge.headless_widget(widget)
      nil -> %{}
    end
  end

  @doc """
  Complete a two-factor sign-in: exchange the `pending_token` from `sign_in/2`
  plus a TOTP or recovery code for the bearer token.

  Body (`application/json`): `{"pending_token": "...", "code": "123456"}`.
  Success → the same `201 Created` payload `sign_in/2` gives a 1FA account,
  including `password_breach` when the sign-in check warned at the password
  step (#3435). That verdict rides in the pending token, because the password
  is not in this request to look up again.
  """
  def verify(conn, params) do
    pending = params["pending_token"]
    code = params["code"]

    with :ok <- require_params([{"pending_token", pending}, {"code", code}]),
         {:ok, resolved} <- PendingSignIn.resolve(:encrypted, conn, pending, :totp),
         {:ok, user} <- SecondFactor.check(resolved.user, code, context: AuthEvents.context(conn)),
         # Only now, and only on success: a wrong code or a spent budget leaves
         # the blob alive, because neither is a failed authentication and
         # neither should turn "that code isn't valid" into "start over".
         #
         # In the `with`, not beside it (#743). Claiming the blob is an INSERT
         # keyed on its `jti`, so a concurrent replay that also had a valid code
         # loses that race and lands here as `:taken` — and must be refused
         # rather than handed a token. Calling this and ignoring the answer
         # would leave exactly the replay the claim exists to stop.
         #
         # It is also what releases the first-factor token from the hold `mint/4`
         # took (#742): until this succeeds, the JWT in the blob authenticates
         # nothing, so a 201 issued without it would be a token the client cannot
         # use.
         :ok <- PendingSignIn.claim(resolved) do
      # The verdict from the first factor, carried in the blob (#3435), not
      # re-read from `user`: `resolve/4` reads the account back from the
      # database, so it carries the token and nothing else from the first
      # step. A policy that moved from warn to block
      # between the two steps still issues the token with the warning, since
      # the lookup ran under the policy of the step that had the password.
      issue_token(conn, user, nil, if(resolved.password_breach?, do: :breached))
    else
      {:missing, detail} ->
        missing_params(conn, detail)

      # Missing, malformed, expired, or naming an account that has since turned
      # two-factor off — plus `:taken`, a blob some other request has already
      # redeemed. All of them mean the same thing to a client: this exchange is
      # over, start again at `POST /api/auth/sign_in`.
      answer when answer in [:error, :taken] ->
        ApiError.send(
          conn,
          :unauthorized,
          "pending_expired",
          gettext("Sign-in is no longer pending. Start again.")
        )

      # Not the same answer (#743). Something could not be *recorded*, which is
      # not "this exchange is over" — so "start again" would be wrong advice as
      # well as a wasted trip through the password step and its throttle. A 503
      # says what is true: this did not complete, try it again shortly.
      #
      # Two things reach here and they leave the blob differently (#742):
      # a failed *claim* leaves it redeemable and the retry works; a failed
      # *release* happens after the claim committed, so the retry answers
      # `pending_expired` and the client restarts. Both are honest terminations,
      # and the second is the safe direction — a token that could not be
      # released stays parked rather than live and unheld.
      :unavailable ->
        ApiError.send(
          conn,
          :service_unavailable,
          "sign_in_unavailable",
          gettext("Sign-in could not be completed right now. Try again in a moment.")
        )

      # Alerting the owner is `SecondFactor.check/2`'s job, shared with the
      # browser prompt (#728) — a door that budgets the code but tells nobody
      # is #726's lesson repeated one layer up.
      {:deny, _user, retry_after_ms} ->
        # The pending token stays valid — the caller has not failed
        # authentication, and telling them to restart would be the wrong answer
        # to "you have tried too often". It will not usually outlive the wait
        # either: the budget window is fifteen minutes and this token lasts
        # five, so a refused client re-runs the password step and lands back
        # here — which buys them nothing, because the budget keys on the account
        # rather than on the token.
        conn
        |> put_resp_header(
          "retry-after",
          Integer.to_string(AccountThrottle.retry_after_seconds(retry_after_ms))
        )
        |> ApiError.send(
          :too_many_requests,
          "too_many_attempts",
          gettext("Too many attempts. Try again later.")
        )

      # `:invalid` from `SecondFactor.check/2` — and a catch-all, because that
      # module is shared with the browser prompt, whose own `else` is equally
      # narrow. Widening its return from `:invalid` to the more idiomatic
      # `{:error, reason}` is a one-line change that would otherwise turn an
      # unauthenticated route into a `WithClauseError` 500 instead of a 401.
      _ ->
        ApiError.send(conn, :unauthorized, "invalid_code", gettext("That code isn't valid"))
    end
  end

  # No second factor was asked for. An account its site holds for one it has
  # not set up (#2247) gets no token: the one the action minted is revoked and
  # the answer is a 403 naming where to set it up, which is a browser page.
  # During the grace period the token is issued and says when that ends.
  defp first_factor_only(conn, user) do
    breach = password_breach(user)

    case TwoFactorRequirement.status(user, conn.assigns.current_org.id) do
      {:enforced, deadline} ->
        second_factor_refused(conn, user, "not_enrolled", deadline)

      {:grace, deadline} ->
        issue_token(conn, user, %{required: true, deadline: deadline}, breach)

      _not_required_or_enrolled ->
        issue_token(conn, user, nil, breach)
    end
  end

  # The sign-in check's warning (#2407): set on the record when the password
  # is in a breach and the administrator's site checks at sign-in under
  # `:warn`. The one-step `201` carries it; a two-factor sign-in carries it in
  # the pending token to `verify/2`'s `201` (#3435).
  defp password_breach(%{__metadata__: %{password_breach: %{status: :breached}}}), do: :breached
  defp password_breach(_user), do: nil

  # `meta.reason` is `"passkey_only"` when the account does hold a factor, a
  # passkey, that this door cannot take; absent when it holds none.
  defp second_factor_refused(conn, user, reason, deadline \\ nil) do
    KilnCMSWeb.AuthController.revoke_first_factor(user.__metadata__[:token])

    event_reason = if reason == "passkey_only", do: "headless_passkey", else: reason
    AuthEvents.second_factor_required(AuthEvents.context(conn), user, "api", event_reason)

    meta =
      %{setup_url: url(conn, ~p"/account/two-factor")}
      |> put_present(:deadline, deadline && DateTime.to_iso8601(deadline))
      |> put_present(:reason, if(reason == "passkey_only", do: reason))

    ApiError.send(
      conn,
      :forbidden,
      "second_factor_required",
      gettext(
        "This site requires two-step sign-in for your account. Set it up in a browser, then sign in again."
      ),
      meta: meta
    )
  end

  defp put_present(map, _key, nil), do: map
  defp put_present(map, key, value), do: Map.put(map, key, value)

  # 200 rather than 201: nothing was created, and a client that keys off the
  # status alone must not mistake this for a token.
  #
  # The breach warning goes into the pending token, not this body (#3435): the
  # caller has not proved the second factor yet, and a warning about the
  # account's password is the account's business only once it has.
  defp two_factor_required(conn, user) do
    pending =
      PendingSignIn.mint_and_hold(:encrypted, conn, user,
        password_breach?: password_breach(user) == :breached
      )

    conn
    |> put_status(:ok)
    |> json(%{
      two_factor_required: true,
      pending_token: pending,
      expires_in: PendingSignIn.max_age()
    })
  end

  defp issue_token(conn, user, second_factor, breach) do
    # Read first: it raises when the memberships can't be read, and then no
    # sign-in is answered, or recorded.
    role = Scoping.effective_tier(user, conn.assigns.current_org.id)

    # Both steps (password, or password then code) end here: the sign-in is
    # complete (#2241).
    AuthEvents.signed_in(conn, user, "password")

    conn
    |> put_status(:created)
    |> json(
      %{
        token: user.__metadata__.token,
        # One shape for both steps, so the contract cannot drift between them.
        #
        # `role` is the caller's EFFECTIVE TIER on the org the request resolved to,
        # not `User.role` (the global one) — since #419 the authorization boundary
        # on org-scoped resources is the per-org tier, so a client pre-shaping its
        # UI (show/hide Approve) on the global role would offer actions the server
        # then refuses on any org where the membership tier is lower (#627). The
        # value therefore changes with the host the client dials; `SetTenant` has
        # already put that org on the conn. `:none` when the user has no tier there.
        user: %{
          id: user.id,
          email: to_string(user.email),
          role: role
        }
      }
      |> with_second_factor(second_factor)
      |> with_password_breach(breach)
    )
  end

  # Additive (#2247): only a sign-in in its grace period carries it, so a
  # client that never meets a requirement sees the shape it always did.
  defp with_second_factor(body, nil), do: body

  defp with_second_factor(body, %{required: true, deadline: deadline}),
    do: Map.put(body, :second_factor, %{required: true, deadline: DateTime.to_iso8601(deadline)})

  # Additive (#2407): only an administrator's sign-in with a breached password,
  # on a site that checks at sign-in under `:warn`, carries it.
  defp with_password_breach(body, nil), do: body

  defp with_password_breach(body, :breached),
    do: Map.put(body, :password_breach, %{status: "breached"})

  # Absent means absent. A field that was *supplied* with the wrong JSON type
  # falls through to the step that owns it, because "pending_token and code are
  # required" is actively misleading advice for a request that sent both — and
  # `code` is the field most likely to arrive unquoted, since most TOTP
  # libraries hand back an integer and six digits look like a number. (Leading
  # zeros make it intermittent, which is worse: `"012345"` stays a string.)
  defp require_params(named) do
    case Enum.filter(named, fn {_name, value} -> is_nil(value) end) do
      [] ->
        :ok

      [{name, _}] ->
        {:missing, gettext("%{name} is required", name: name)}

      missing ->
        {:missing,
         gettext("%{names} are required", names: Enum.map_join(missing, " and ", &elem(&1, 0)))}
    end
  end

  defp unauthorized(conn),
    do:
      ApiError.send(
        conn,
        :unauthorized,
        "invalid_credentials",
        gettext("Invalid email or password")
      )

  defp missing_params(conn, detail),
    do: ApiError.send(conn, :unprocessable_entity, "missing_parameters", detail)
end
