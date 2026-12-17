defmodule KilnCMS.Accounts.SecondFactor do
  @moduledoc """
  Checks a submitted second factor — a TOTP code, or a one-time recovery code —
  against an account (#331, #726).

  One implementation, because there are two surfaces that reach it: the browser
  prompt at `/sign-in/verify` (`KilnCMSWeb.TwoFactorController`) and the headless
  exchange at `POST /api/auth/sign_in/verify` (`KilnCMSWeb.ApiAuthController`).
  A second copy is a second place for the two to disagree about what counts as
  the same code.

  (The *normalization* half of that agreement lives one level further down, in
  `KilnCMS.Accounts.Totp.valid?/3`, because there is a third caller — the
  enrolment and disable forms go through
  `KilnCMS.Accounts.Validations.ValidTotpCode`, which has no recovery-code
  fallback and so cannot come through here. Putting the whitespace strip in this
  module left `123 456` working at sign-in and failing at disable.)

  ## TOTP first, then recovery codes

  Both are checked against a single submission because the user is given one
  field. They also share one budget: an attacker who cannot guess the TOTP will
  pivot to the recovery codes, and two budgets would simply be one budget twice
  as large.

  `check/3` and its passkey twin `check_passkey/3` (#2247) are the whole
  public surface, and they own charge → verify → forgive
  so that ordering is a property of this module rather than of two call sites —
  see `KilnCMS.Accounts.AccountThrottle`'s moduledoc on why the gate must be
  the counter rather than a check followed by a later increment. The code check
  alone is private: there is no caller for an unbudgeted one, and offering it
  would be offering the check-then-count shape back.

  ## A missing secret must not take the recovery codes with it

  An account can be `totp_enabled?` (which reads `totp_confirmed_at`) while its
  `totp_secret` is nil — not through any shipped action, but a partial write, a
  restore, or a future "rotate the secret" action all produce it. Recovery codes
  are exactly the escape hatch for "the authenticator is unavailable", and they
  need no secret, so the nil case falls *through* to them rather than short-
  circuiting to `:invalid`. Short-circuiting would have made such an account
  unreachable through both surfaces, burning one of five attempts per try, with
  no self-service remedy — a floor that also removes the ladder.
  """

  alias KilnCMS.Accounts
  alias KilnCMS.Accounts.AccountThrottle
  alias KilnCMS.Accounts.SignInAlert
  alias KilnCMS.Accounts.SignInVelocity
  alias KilnCMS.Accounts.Totp
  alias KilnCMS.Accounts.TotpSecrets
  alias KilnCMS.Accounts.WebAuthn
  alias KilnCMS.Challenge.Gate
  alias KilnCMS.Security.AuthEvents

  @doc """
  The whole second-factor step for a sign-in gate: charge, verify, forgive
  (#714, #726, #728, #745).

      :ok             -> {:ok, user}
      wrong code      -> :invalid
      budget spent    -> {:deny, user, retry_after_ms}

  One function because the **order** is the thing worth protecting, and it was
  previously enforced by prose in two places. `AccountThrottle`'s moduledoc
  names check-then-count as the bug class it exists to prevent: the charge has
  to land before the code is looked at, or a burst of simultaneous submissions
  all read "under budget" and all get a full verification. Getting it backwards
  fails *silently* — still 401ing wrong codes, just with an unbounded budget.
  As a property of this module it cannot be got backwards at a call site.

  The refusal carries the user back out because a `with`'s `else` cannot see
  its clause bindings, and both gates need it for the `retry-after` header.

  The owner alert (#728) belongs here rather than to the budget itself:
  `KilnCMS.Accounts.Changes.ThrottleSecondFactor` charges the same bucket from
  `/editor/settings` (#727), and that refusal is different news — the person
  there holds a session, not a first factor. See #757.
  """
  @spec check(Accounts.User.t(), term(), keyword()) ::
          {:ok, Accounts.User.t()} | :invalid | {:deny, Accounts.User.t(), non_neg_integer()}
  def check(user, code, opts \\ []) do
    # The audit context (`KilnCMS.Security.AuthEvents.context/2`) of the door
    # that asked: where a refused code or a lockout is recorded (#2241), and
    # what a recovery code's use is attributed to. Without it nothing is.
    context = Keyword.get(opts, :context, %{})

    charged(user, context, :totp, fn -> verify(user, code, context) end)
  end

  @doc """
  `check/3` for a passkey at the second-factor prompt (#2247): `assertion` is
  `{challenge, payload}` — the step-up challenge this pending sign-in parked
  and the browser's assertion over it.

  The same three answers, and the same order, for the same reason: the passkey
  is the other way to pass this step, so it shares the code's budget, its
  owner alert and its failure event, and a verified one clears the sign-in
  counter exactly as a verified code does. A door that verified passkeys
  outside this would be a second, unbudgeted second factor.

  The assertion itself is `KilnCMS.Accounts.WebAuthn.verify_step_up/3`'s.
  """
  @spec check_passkey(Accounts.User.t(), {Wax.Challenge.t(), map()}, keyword()) ::
          {:ok, Accounts.User.t()} | :invalid | {:deny, Accounts.User.t(), non_neg_integer()}
  def check_passkey(user, {%Wax.Challenge{} = challenge, payload}, opts \\ []) do
    context = Keyword.get(opts, :context, %{})

    charged(user, context, :passkey, fn ->
      case WebAuthn.verify_step_up(challenge, payload, user) do
        {:ok, verified} -> {:ok, mark(verified, :passkey)}
        {:error, _reason} -> :invalid
      end
    end)
  end

  # Charge, then run `verify`, then audit and forgive — or refuse with the
  # owner alerted. The one place either factor's order is written. `factor`
  # (`:totp` or `:passkey`) labels a refusal by the channel it came through
  # (#2826): the code form is one opaque field, so a failed recovery-code
  # attempt is honestly recorded as `"totp"`.
  defp charged(user, context, factor, verify) do
    case AccountThrottle.consume_second_factor(user.id) do
      :allow ->
        verify.() |> audit_failure(user, context, factor) |> forgive_on_success(context)

      {:deny, retry_after_ms} ->
        SignInAlert.second_factor_locked(user)
        AuthEvents.locked(context, user, "second_factor", "second_factor", user.id)
        {:deny, user, retry_after_ms}
    end
  end

  defp audit_failure(:invalid, user, context, factor) do
    AuthEvents.second_factor_failed(context, user, factor)
    :invalid
  end

  defp audit_failure(verified, _user, _context, _factor), do: verified

  # Someone whose authenticator was a minute out of sync, or who fumbled a
  # recovery code, has now proved they hold the factor; carrying those failures
  # into their next sign-in would lock out the person the budget protects.
  # Keyed on the verified record rather than the one passed in. They are the
  # same id — `:consume_totp_recovery_code` only rewrites the hash list — but
  # forgiving what was actually proved is the reading that stays correct if that
  # ever changes.
  #
  # The **sign-in** counter is forgiven here too (#742) — and for an account
  # that owes a second factor, this is the only place it is
  # (`ForgiveSignInThrottle` and the passkey path forgive it as well, but
  # neither is reachable by finishing a code prompt).
  # `ThrottleSignIn` charges it at the password step and no longer clears it for
  # a 2FA account, because a first factor that stops at the code prompt is not a
  # completed sign-in — it is exactly what an attacker holding a stuffed
  # password produces, over and over, resetting the counter each time. This is
  # the moment the sign-in is genuinely complete, so this is where it is
  # cleared. Keyed on the address rather than the id, matching what
  # `ThrottleSignIn` charged; `AccountThrottle.digest/1` normalizes both, so a
  # differently-cased submission still resolves to the same bucket.
  #
  # It resolves the address's failed sign-ins on the deployment-wide signal
  # too (`SignInVelocity.release/2`), for a sign-in whose password step did
  # not already, and clears the API sign-in's count for this address from the
  # client range that finished it (`Gate.forgive_sign_in/2`).
  defp forgive_on_success({:ok, verified}, context) do
    AccountThrottle.forgive_second_factor(verified.id)
    AccountThrottle.forgive(to_string(verified.email))
    Gate.forgive_sign_in(context, to_string(verified.email))
    SignInVelocity.release(to_string(verified.email), SignInVelocity.client_ip(context))
    {:ok, verified}
  end

  defp forgive_on_success(:invalid, _context), do: :invalid

  # Verifies `code` against `user`'s TOTP secret, falling back to their recovery
  # codes. `{:ok, user}` — the *updated* record when a recovery code was burned,
  # carrying the caller's `__metadata__` (and so the first-factor token)
  # forward — or `:invalid`.
  @spec verify(Accounts.User.t(), term(), map()) :: {:ok, Accounts.User.t()} | :invalid
  defp verify(user, code, context) when is_binary(code) do
    secret = TotpSecrets.live(user)

    if is_binary(secret) and Totp.valid?(secret, code) do
      {:ok, mark(user, :totp)}
    else
      case recovery_code(user, code, context) do
        {:ok, updated} -> {:ok, mark(updated, :recovery)}
        other -> other
      end
    end
  end

  defp verify(_user, _code, _context), do: :invalid

  # Which factor was actually accepted, carried on the returned record's Ash
  # metadata (#786). A recovery-code sign-in is what lets a gate mark the session
  # as recovery-established, so a later re-enrolment through `:confirm_totp` can
  # promote a new secret over the live one without a current code — the owner who
  # lost their authenticator has none to give. Metadata, not the return shape, so
  # neither sign-in gate's `{:ok, user}` match changes.
  defp mark(user, method), do: Ash.Resource.put_metadata(user, :second_factor_method, method)

  # An empty set is checked here rather than left to the action: with no hashes
  # stored there is nothing a code could match, and skipping the changeset keeps
  # the wrong-code path — the only path a grinder ever takes — off the Ash
  # pipeline entirely.
  defp recovery_code(%{totp_recovery_hashes: hashes}, _code, _context) when hashes in [nil, []],
    do: :invalid

  defp recovery_code(user, code, context) do
    # authorize?: false — pre-auth — the second factor is what is being
    # checked, so the sign-in has no actor yet. The consume action verifies
    # and burns the code in one write; it is not reachable any other way.
    case Accounts.consume_totp_recovery_code(user, %{code: code},
           authorize?: false,
           context: context
         ) do
      # The consume action returns a fresh record; the caller's metadata (the
      # already-minted first-factor token) is reattached so the sign-in can be
      # completed from it.
      {:ok, updated} -> {:ok, %{updated | __metadata__: user.__metadata__}}
      {:error, _reason} -> :invalid
    end
  end
end
