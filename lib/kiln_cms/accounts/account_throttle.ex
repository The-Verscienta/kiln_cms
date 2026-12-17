defmodule KilnCMS.Accounts.AccountThrottle do
  @moduledoc """
  Per-account budgets for the credential and mail-triggering auth flows (#478).

  `KilnCMSWeb.RateLimit`'s `:auth` bucket keys strictly on the client IP, so an
  attacker rotating addresses gets a fresh window per address against the same
  account. TOTP and passkeys mitigate that, but neither is mandatory. This is the
  other axis: a budget that follows the **account**, wherever the attempts come
  from.

  ## Flat and bounded, deliberately

  `@budget` attempts per `@window`, and that is the whole policy. No escalating
  tiers, no strike history: the issue that asked for this named the reason —
  *hard lockout is a trivial denial-of-service against any known email address*.
  A lockout that lengthens each time an attacker burns a window is a hard lockout
  wearing a costume; ten wrong guesses would let anyone keep a named editor out
  of the console indefinitely for the price of a few requests an hour.

  What a flat window buys is still most of the value: an attacker goes from
  unlimited guesses per account to `@budget` per `@window`, and the worst a
  victim suffers is the tail of one window. A *completed* sign-in clears the
  counter outright, so a user who mistypes twice and then gets it right starts
  from zero rather than carrying failures into their next session. "Completed"
  is load-bearing for a 2FA account: since #742 the password succeeding is not
  enough, because a first factor that stops at the code prompt is precisely
  what an attacker holding a stuffed password produces.

  Sign-in isn't the only way to prove you own the account, so a completed
  password reset and a passkey sign-in call `forgive/1` too — otherwise the one
  remedy a locked-out owner has would be the one thing the lock forbids.

  ## One atomic operation, not check-then-count

  Every charge is a single increment-and-compare — one Postgres upsert in
  `KilnCMS.Accounts.ThrottleStore.hit/5`, as it was one `:ets.update_counter`
  before #1619. A
  read followed by a later increment is not the same thing: a burst of
  simultaneous requests would all read "under budget", all proceed, and all get
  a full password verification — which is precisely the shape of the attack this
  exists to bound. So `consume/1` is the only gate, it runs once per attempt,
  and nothing reads the counter to decide.

  ## The pre-account buckets never reveal whether an account exists

  Every bucket reached *before* an account is known — sign-in and the two mail
  budgets — keys on the **submitted identifier**, normalized and hashed, never on
  a resolved user id. An address with no account throttles exactly like
  one with an account, the caller renders the refusal as the same generic
  failure a wrong password produces, and
  `KilnCMS.Accounts.Preparations.ThrottleSignIn` spends the same bcrypt time on
  a refusal that AshAuthentication spends on a miss, so the refusal is not a
  timing oracle either.

  The second-factor bucket (below) is the exception that proves the rule: it
  keys on a resolved user id, and it can, because by the time it is reached the
  caller has already proved the first factor and the account is not in question.

  The hash is not decoration: this store is a security control keyed on user
  identifiers, and it survives into database backups, crash dumps and
  `:observer`. (`ThrottleStore` hashes the key once more before storing it, so
  every row's key is a fixed 32 bytes whatever was submitted.)

  ## The second factor gets a tighter budget of its own (#714)

  The second factor is the thing that is supposed to survive a leaked or stuffed
  password, so it is the one place where "the attacker already has the first
  factor" is the *starting* assumption rather than the worst case. Someone at
  `/sign-in/verify` holds a valid `:pending_2fa` token, and without a budget
  they can grind the six-digit space — 10^6, and TOTP accepts a skew window — at
  whatever rate their IP pool allows.

  `PendingSignIn.max_age/0` is no bound on that: re-running the password step
  mints a fresh pending token, so the five-minute window is one request away
  from being renewed. That is why this budget keys on the account rather than on
  the pending token — minting a new token buys no new attempts.

  Renewing it is no longer *free*, either. Until #742 the password step also
  forgave the sign-in counter, because it succeeded; now it does not for a 2FA
  account, so each renewal costs one unit of `@budget`. That is a second, looser
  ceiling on the same attack — and it composes: an account whose second factor
  is locked out spends sign-in budget on every retry, so one cause can fill both
  buckets. See `KilnCMS.Accounts.SignInAlert` on why the first-factor mail's
  copy has to read sanely for an owner who did that to themselves.

  Tighter than sign-in, deliberately. A six-digit code is guessable in a way a
  password is not, and a legitimate user is reading theirs off a screen — five
  wrong ones is already a bad day, not a typo.

  Keyed on the **user id**, not on a submitted identifier. By this point the
  account is known (the pending token names it and is signed), so there is no
  enumeration concern to defend against and nothing an attacker could aim at
  someone else's bucket. It still goes through `key/2` and so is still hashed:
  the saving is one SHA-256 per attempt, and one key-building path that every
  bucket shares is worth more than that.

  TOTP codes and recovery codes share the budget. An attacker who cannot guess
  the code will pivot to the codes, and they are drawn from the same pool — two
  budgets would simply be one budget twice as large.

  ## Mail-triggering requests get their own budget

  Password-reset and magic-link requests aren't a credential-stuffing vector —
  they're a mailbomb. So are a site's invitations and "you were added to a site"
  notices (#2135): an admin names the address, and the mail lands on whoever
  owns it. A flat per-address budget, enforced at the senders, which
  are the outbound boundary every entry point passes through.

  This one cuts both ways and the trade is deliberate: an attacker who spends a
  victim's mail budget delays that victim's own reset mail until the window
  rolls. The budget is therefore generous, per-hour rather than per-day, and
  every refusal is logged so an operator can see recovery being suppressed
  rather than guess at it.

  ## A site's invitations spend that site's share

  Invitations are the one mail budget a site admin can charge, so each site's
  invitations spend that site's own budget for the address, and a platform
  admin's spend the operator's. The budget is split by who sends:

    * a platform admin spends `allow_mail?(:invitation, address)`, the
      operator's share, which no site's sends touch;
    * anyone else spends `allow_site_invitation?/2`: the site's own share of
      the address, `invitation_site_mail_budget` per mail window (default:
      `mail_budget`), and then a ceiling across all sites,
      `invitation_tenant_ceiling` (default: four shares), which bounds the
      invitations one address receives from all sites together.

  Each site's **first** invitation to an address in a window goes whatever
  the ceiling, and is counted against it. A send the ceiling refuses is
  handed back to the site's share, so the share counts only invitations that
  were sent.

  Both site buckets key on the mailbox (`KilnCMS.Mail.canonical_mailbox/1`),
  so `ada+1@` and `ada@` spend one share and one ceiling.

  ## Scope: the cluster, not the node (#1619)

  Every budget here lives in `KilnCMS.Accounts.ThrottleStore` — a counter table
  in Postgres — so it holds across every node and survives a restart. Until
  #1619 they lived in each node's ETS, where N nodes meant N budgets and a
  deploy forgave every attempt (threat-model residual 10).

  Still nothing on the user row. Counters there would turn every guess into a
  write to a row the attacker chooses, and leave an unknown address with nowhere
  to count, which is what reopens account enumeration. A counter row is keyed on
  a hash and names no account.

  When the database cannot answer, each budget is counted on the node instead —
  the bound Kiln shipped before #1619, never a weaker one. `ThrottleStore`'s
  moduledoc argues that fail direction.

  Every limit is config-overridable so the test suite can pin them:

      config :kiln_cms, KilnCMS.Accounts.AccountThrottle,
        budget: 3, window: :timer.seconds(1), mail_budget: 2, unlock_mail_budget: 1

  That includes `alert_window`, the six hours the four alert windows
  (`alert_allowed?/1`, `breach_alert_allowed?/1`,
  `second_factor_alert_allowed?/1`, `settings_second_factor_alert_allowed?/1`)
  share, so a test can pin it and no boundary falls between a claim and the
  assertion that it is spent (#3611).
  """
  require Logger

  alias KilnCMS.Accounts.ThrottleStore

  # Twenty, not ten (#762). Since #742 a successful password no longer clears
  # this counter for an account that owes a second factor — deliberately, because
  # a first factor that stops at the code prompt is exactly what an attacker
  # holding a stuffed password produces. The side effect is that this budget and
  # the second-factor one now COMPOSE, and one cause can fill both.
  #
  # The realistic trigger has no attacker in it. #727 shares the second-factor
  # bucket with `/editor/settings`, so an owner who fumbles five codes
  # regenerating their recovery set is denied at the code prompt, re-enters
  # their password across the fifteen-minute window as the controller's own
  # comment tells them to, spends all ten units, and is refused the FIRST factor
  # as well — then mailed "Repeated sign-in attempts to your account have not
  # succeeded" about themselves. Their only escape is a password reset they do
  # not need.
  #
  # That is the hard-lockout shape this moduledoc argues against, arriving by
  # composition rather than by design. Twenty keeps an attacker bound in the same
  # order of magnitude — still not unlimited guesses, still one window's tail at
  # worst — while putting the self-inflicted case out of practical reach.
  #
  # The alternatives were considered and rejected: refunding the first factor on
  # a second-factor denial reopens #742's unbounded token-minting loop, and a
  # "hand back one unit" primitive would mean a charge is no longer one atomic
  # increment-and-compare, which is load-bearing (see below). Moving a number
  # adds no new failure mode; both of those do.
  @budget 20
  @window :timer.minutes(15)

  # Sign-in attempts that need no human-verification challenge (#2249).
  @free_bucket "challenge:free_signin"

  # The same, on the API sign-in, per account and client range: what the gate
  # decides by there (`KilnCMS.Challenge.Gate`), beside the account-wide count.
  @free_api_bucket "challenge:free_signin_api"

  # A tally, never a gate (#3437): the sign-ins refused in this window because
  # the password is breached, so the pause mail can say why the counter filled.
  @block_bucket "signin:breached_block"

  @second_factor_budget 5
  @second_factor_window :timer.minutes(15)

  # Passkey registrations per account (#2247). Every one mails the owner
  # (`KilnCMS.Accounts.SecondFactorNotice`), so this is that mail's flood
  # bound: a stolen session can add at most this many an hour, and
  # `KilnCMS.Accounts.Passkey.max_per_account/0` caps the total. Generous for
  # someone enrolling a laptop, a phone and two security keys in one sitting.
  @passkey_registration_budget 5
  @passkey_registration_window :timer.hours(1)

  # Every bucket this module charges, for `forget_all/0`.
  @buckets ~w(signin challenge:free_signin challenge:free_signin_api signin:breached_block 2fa signin:alert signin:breach-alert 2fa:alert 2fa:settings-alert mail:password_reset mail:magic_link mail:registration_notice
               mail:invitation mail:membership_notice mail:sign_in_unlock mail:enrolment_proof
               mail:confirmation_resend
               passkey:register mail:invitation_sender mail:invitation:site
               mail:invitation:tenants)

  @mail_budget 5
  @mail_window :timer.hours(1)

  # Unlock-link mail (#2250) gets a smaller share of the same window. It only
  # goes to an account that is already paused, and an owner who needs more
  # than three links in an hour is better served by a password reset, which
  # lifts the pause too.
  @unlock_mail_budget 3

  # Email-proof codes for setting up a second factor (#2247,
  # `KilnCMS.Accounts.EnrolmentProof`): asked for from a signed-in session, so
  # a smaller share again. Three codes an hour is a typo and two resends.
  @enrolment_proof_mail_budget 3

  # A new confirmation link asked for from `/account` (#2607,
  # `KilnCMS.Accounts.ConfirmationResend`): signed in, unconfirmed, and waiting
  # on a registration. The same three an hour as enrolment proofs, for the same
  # reason. The link lasts days, so a fourth in one hour is never needed, and
  # the address may belong to someone other than the person signed in: anyone
  # can register an account for any address.
  @confirmation_resend_mail_budget 3

  # Invitations one person may send in the mail window, whatever the
  # addresses (#2451). The per-address budget bounds what one recipient
  # receives; this bounds what one sender, a site admin included, can make the
  # instance mail out. Thirty an hour is a team onboarded by hand.
  @invitation_sender_budget 30

  # A site's invitations to one address are charged to that site's share
  # first, then to a ceiling across every site (see the moduledoc). The share
  # defaults to `mail_budget`; the ceiling to this many shares.
  @invitation_tenant_ceiling_shares 4
  @site_invitation_bucket "mail:invitation:site"
  @tenant_invitation_bucket "mail:invitation:tenants"

  @mail_purposes [
    :password_reset,
    :magic_link,
    :registration_notice,
    :invitation,
    :membership_notice,
    :sign_in_unlock,
    :enrolment_proof,
    :confirmation_resend
  ]

  # One "someone is guessing at your password" mail per address per window,
  # however long the attack runs.
  @alert_window :timer.hours(6)

  @typedoc "What filled a sign-in counter, for the pause mail (`sign_in_pause_cause/1`)."
  @type pause_cause :: :none | :some_blocks | :blocks_only

  @type purpose ::
          :password_reset
          | :magic_link
          | :registration_notice
          | :invitation
          | :membership_notice
          | :sign_in_unlock
          | :enrolment_proof
          | :confirmation_resend

  @doc """
  Charges one sign-in attempt against this identifier.

  `{:deny, retry_after_ms}` once the window's budget is spent. This is the gate
  *and* the counter — a single atomic increment-and-compare, so a simultaneous
  burst can't all pass a check that a later increment would have failed.
  """
  @spec consume(String.t()) :: :allow | {:deny, non_neg_integer()}
  def consume(identifier), do: charge("signin", identifier, window(), budget())

  @doc """
  How many sign-in attempts this identifier has made in the current window,
  charging nothing (#2249).

  A read of the budget `consume/1` charges, for checking that an attempt the
  human-verification gate refused cost the account nothing. The gate itself
  decides on its own free-attempt bucket (`spend_free_attempt/2`), not on this.
  Keyed on the submitted identifier like `consume/1`, so an address with no
  account reads exactly as one with an account does. A read, never a gate:
  `consume/1` still decides admission.
  """
  @spec sign_in_attempts(String.t()) :: non_neg_integer()
  def sign_in_attempts(identifier), do: ThrottleStore.peek("signin", digest(identifier), window())

  @doc """
  Clears the sign-in counter for this identifier, and its free attempts
  before a human-verification challenge (#2249).

  Called on any proof of ownership — a completed password sign-in, a verified
  second factor (`KilnCMS.Accounts.SecondFactor.check/2`, which is the *only*
  releaser for a 2FA account since #742), a completed password reset, a passkey
  sign-in. A locked-out owner whose only remedy was the thing being blocked
  would have no remedy at all.

  Also clears the tally of breached-password refusals (`note_sign_in_block/1`),
  which describes only the attempts the sign-in counter holds.
  """
  @spec forgive(String.t()) :: :ok
  def forgive(identifier) do
    drop("signin", identifier)
    drop(@free_bucket, identifier)
    drop(@block_bucket, identifier)
  end

  @doc """
  Notes that a sign-in of this identifier was refused because its password is
  in a known breach (#3437). Charges no budget.

  A tally beside the sign-in counter, on the same window, so the pause mail
  (`sign_in_pause_cause/1`) can tell a pause made of those refusals from one
  made of guesses. The attempt is still charged to `consume/1`'s budget like
  any other; this changes nothing about who is admitted. Keyed on the
  submitted identifier like `consume/1`.
  """
  @spec note_sign_in_block(String.t()) :: :ok
  def note_sign_in_block(identifier) do
    ThrottleStore.count(@block_bucket, digest(identifier), window())
    :ok
  end

  @doc """
  What filled this identifier's sign-in counter, for the pause mail (#3437):
  `:blocks_only` when the breached-password refusals noted this window reach
  the budget, `:some_blocks` when there are some, `:none` otherwise. One read,
  charging nothing, and never a gate.

  The tally and the counter share a window but are not one row, so a
  forgiveness or a window boundary that lands between them can only move the
  answer between the two breached wordings, or to `:none`; it never changes
  whether anyone is admitted.
  """
  @spec sign_in_pause_cause(String.t()) :: pause_cause()
  def sign_in_pause_cause(identifier) do
    case ThrottleStore.peek(@block_bucket, digest(identifier), window()) do
      0 -> :none
      blocks -> if blocks >= budget(), do: :blocks_only, else: :some_blocks
    end
  end

  @doc """
  Whether this identifier's sign-in budget is spent for the current window,
  charging nothing (#2250).

  `sign_in_attempts/1` against the budget `consume/1` enforces, so the two
  cannot disagree about where the line is. A read for the unlock mail, which
  goes only to an account that is actually paused; never a gate.
  """
  @spec sign_in_paused?(String.t()) :: boolean()
  def sign_in_paused?(identifier), do: sign_in_attempts(identifier) >= budget()

  @doc """
  Lifts the sign-in pause on this identifier (#2250): clears the sign-in
  counter, and the tally of breached-password refusals that describes it
  (#3437), and nothing else.

  Narrower than `forgive/1` on purpose. An unlock link proves the mailbox, not
  the password, so it does not hand back the free attempts before a
  human-verification challenge (`challenge:free_signin`), and it touches none
  of the per-address buckets, the second-factor budget or the alert windows.
  Whoever signs in next still pays the challenge, the per-IP limit and the
  second factor exactly as before.

  `{:error, :unavailable}` when the shared counter store could not take the
  delete (#2511): the pause is then still on for every node that reads the
  store, so a caller must not report it lifted. Both buckets are attempted
  either way, and repeating the call is harmless: it only deletes.
  """
  @spec unlock(String.t()) :: :ok | {:error, :unavailable}
  def unlock(identifier) do
    key = digest(identifier)

    case {ThrottleStore.clear("signin", key), ThrottleStore.clear(@block_bucket, key)} do
      {:ok, :ok} -> :ok
      _either_unavailable -> {:error, :unavailable}
    end
  end

  @doc """
  The per-account sign-in budget `consume/1` enforces in a window, as
  configured: what `KilnCMS.Challenge.threshold(:api_account_ceiling)` must
  stay below.
  """
  @spec sign_in_budget() :: pos_integer()
  def sign_in_budget, do: budget()

  @doc """
  Spends one of this identifier's sign-in attempts that need no
  human-verification challenge (#2249): `:free` while fewer than `free` have
  been spent in the account window, `:spent` from then on.

  Its own bucket, and one atomic increment-and-compare like `consume/1`, so a
  simultaneous burst cannot all read "under the threshold" and skip the
  challenge together — at most `free` of them do. Spending it costs the account
  nothing: `consume/1`'s budget is still charged only for an attempt the
  challenge admits. Cleared with the sign-in counter by `forgive/1`, so a
  completed sign-in starts the owner from zero on both.
  """
  @spec spend_free_attempt(String.t(), pos_integer()) :: :free | :spent
  def spend_free_attempt(identifier, free) when is_integer(free) and free > 0 do
    case charge(@free_bucket, identifier, window(), free) do
      :allow -> :free
      {:deny, _retry_after} -> :spent
    end
  end

  @doc """
  `spend_free_attempt/2` for the API sign-in: the same allowance of `free`
  attempts on the same window, counted per identifier **and** client range
  (`KilnCMS.Security.Cidr.client_range/1`), so failures from one range do not
  make another range ask for a challenge on this address. Keyed on the
  submitted identifier, never a resolved account. Cleared by
  `forgive_api_attempts/2`.
  """
  @spec spend_free_api_attempt(String.t(), String.t(), pos_integer()) :: :free | :spent
  def spend_free_api_attempt(identifier, range, free)
      when is_binary(range) and is_integer(free) and free > 0 do
    case ThrottleStore.hit(@free_api_bucket, api_key(identifier, range), window(), free) do
      {:allow, _count} -> :free
      {:deny, _retry_after} -> :spent
    end
  end

  @doc """
  Clears `spend_free_api_attempt/3`'s count for this identifier from `range`:
  a sign-in completed from there.
  """
  @spec forgive_api_attempts(String.t(), String.t()) :: :ok
  def forgive_api_attempts(identifier, range) when is_binary(range),
    do: ThrottleStore.forget(@free_api_bucket, api_key(identifier, range))

  # The address digest first, so two identifiers never share a key whatever
  # the range text.
  defp api_key(identifier, range), do: digest(identifier) <> ":" <> range

  @doc """
  Charges one second-factor attempt against this account (#714).

  `user_id` comes from the signed `:pending_2fa` token, so it names an account
  the caller has already proved the first factor for. One charge per submitted
  code, whether it is checked as a TOTP code or as a recovery code — see the
  moduledoc for why those share a budget.
  """
  @spec consume_second_factor(String.t()) :: :allow | {:deny, non_neg_integer()}
  def consume_second_factor(user_id),
    do: charge("2fa", user_id, second_factor_window(), second_factor_budget())

  @doc """
  Clears the second-factor counter for this account.

  Called on a verified code, for the same reason `forgive/1` is called on a
  verified password: a user whose authenticator was a minute out of sync, or who
  fumbled a recovery code, has now proved they hold the factor, and carrying
  their failures into the next sign-in would lock out the person the budget
  exists to protect.
  """
  @spec forgive_second_factor(String.t()) :: :ok
  def forgive_second_factor(user_id), do: drop("2fa", user_id)

  @doc """
  Charges one passkey registration against this account (#2247).

  Keyed on the user id: the account is known (the ceremony runs for a signed-in
  user), so there is nothing to enumerate. Charged by
  `KilnCMS.Accounts.Changes.ThrottlePasskeyRegistration` before the
  registration's transaction, once per verified attestation that reaches the
  action, whether or not the row is then written.
  """
  @spec consume_passkey_registration(String.t()) :: :allow | {:deny, non_neg_integer()}
  def consume_passkey_registration(user_id),
    do:
      charge(
        "passkey:register",
        user_id,
        passkey_registration_window(),
        passkey_registration_budget()
      )

  @doc """
  Whether the person `sender_id` may send another invitation (#2451),
  consuming that budget if so: `invitation_sender_budget` sends per mail
  window, keyed on the sender's account rather than the address. Charged by
  `KilnCMS.Accounts.Changes.SendInvitation` before the per-address budget
  (`allow_mail?(:invitation, address)` for a platform admin,
  `allow_site_invitation?/2` for anyone else), so a site admin cannot spend
  the instance's mail reputation by inviting address after address. A refusal
  is logged, as for the per-address budget.
  """
  @spec allow_invitation_from?(String.t()) :: boolean()
  def allow_invitation_from?(sender_id) when is_binary(sender_id) do
    case charge(
           "mail:invitation_sender",
           sender_id,
           mail_window(),
           config(:invitation_sender_budget, @invitation_sender_budget)
         ) do
      :allow ->
        true

      {:deny, retry_after_ms} ->
        Logger.warning(
          "Refused an invitation: per-sender budget spent, " <>
            "#{div(retry_after_ms, 1000)}s remaining."
        )

        false
    end
  end

  @doc """
  Whether a site may send another invitation to `address` (#2451), charging
  that site's share of the address and, if the share admits it, the ceiling
  across all sites. For every invitation not sent by a platform admin; a
  platform admin's spend `allow_mail?(:invitation, address)` instead, and
  never charge or meet the ceiling. See the moduledoc's "A site's invitations
  spend that site's share".

  `org_id` is the invitation's site. `:allow`, or `{:refused, which}`:

    * `:site_share` — this site has sent the address
      `invitation_site_mail_budget` invitations in the mail window. The
      ceiling is not charged: nothing goes out;
    * `:ceiling` — the sites together have sent the address
      `invitation_tenant_ceiling` invitations in the window. Never for this
      site's first invitation to the address in the window, which the ceiling
      always lets through (and counts). The site's share is handed back, so
      it counts only invitations that were sent.

  Both keyed on the mailbox (`KilnCMS.Mail.canonical_mailbox/1`), so a
  `+tag` spends the plain address's share. Every call charges the site's
  share, a refused one included, except one the ceiling refuses. A refusal is logged with the site and the bucket, never the
  address.
  """
  @spec allow_site_invitation?(String.t(), String.t() | Ash.CiString.t()) ::
          :allow | {:refused, :site_share | :ceiling}
  def allow_site_invitation?(org_id, address) when is_binary(org_id) do
    mailbox = KilnCMS.Mail.canonical_mailbox(address)

    case ThrottleStore.hit(
           @site_invitation_bucket,
           digest(site_subject(org_id, mailbox)),
           mail_window(),
           invitation_site_mail_budget()
         ) do
      {:allow, count} ->
        charge_tenant_ceiling(org_id, mailbox, count == 1)
        |> refund_site_share_on_ceiling(org_id, mailbox)

      {:deny, retry_after_ms} ->
        Logger.warning(
          "Refused an invitation from site #{org_id}: the site's per-address " <>
            "budget (#{@site_invitation_bucket}) is spent, " <>
            "#{div(retry_after_ms, 1000)}s remaining."
        )

        {:refused, :site_share}
    end
  end

  # The site's share counts only invitations that were sent: a send the
  # ceiling refuses hands its unit back.
  defp refund_site_share_on_ceiling({:refused, :ceiling} = refused, org_id, mailbox) do
    ThrottleStore.refund(
      @site_invitation_bucket,
      digest(site_subject(org_id, mailbox)),
      mail_window()
    )

    refused
  end

  defp refund_site_share_on_ceiling(verdict, _org_id, _mailbox), do: verdict

  # Charged only once the site's share admits the send, so a refused attempt
  # never charges the ceiling. A site's first send in the window passes even
  # over the ceiling.
  defp charge_tenant_ceiling(org_id, mailbox, first_in_window?) do
    case ThrottleStore.hit(
           @tenant_invitation_bucket,
           digest(mailbox),
           mail_window(),
           invitation_tenant_ceiling()
         ) do
      {:allow, _count} ->
        :allow

      {:deny, _retry_after_ms} when first_in_window? ->
        Logger.info(
          "Let an invitation from site #{org_id} past the cross-site per-address " <>
            "ceiling (#{@tenant_invitation_bucket}): it is the site's first to the " <>
            "address this window."
        )

        :allow

      {:deny, retry_after_ms} ->
        Logger.warning(
          "Refused an invitation from site #{org_id}: the cross-site per-address " <>
            "ceiling (#{@tenant_invitation_bucket}) is spent, " <>
            "#{div(retry_after_ms, 1000)}s remaining. If this repeats, sites may " <>
            "be mailing one inbox together."
        )

        {:refused, :ceiling}
    end
  end

  @doc """
  Clears this site's invitation share for `address`, and the ceiling across
  sites for it (a test seam).
  """
  @spec forget_site_invitation(String.t(), String.t() | Ash.CiString.t()) :: :ok
  def forget_site_invitation(org_id, address) when is_binary(org_id) do
    mailbox = KilnCMS.Mail.canonical_mailbox(address)
    drop(@site_invitation_bucket, site_subject(org_id, mailbox))
    drop(@tenant_invitation_bucket, mailbox)
  end

  defp site_subject(org_id, mailbox), do: "#{org_id}:#{mailbox}"

  @doc "Clears this sender's invitation budget (a test seam)."
  @spec forget_invitation_sender(String.t()) :: :ok
  def forget_invitation_sender(sender_id), do: drop("mail:invitation_sender", sender_id)

  @doc "Clears this account's passkey-registration budget (a test seam)."
  @spec forget_passkey_registrations(String.t()) :: :ok
  def forget_passkey_registrations(user_id), do: drop("passkey:register", user_id)

  @doc """
  Whether the owner of this identifier should be told their account is being
  guessed at, consuming that budget if so.

  Separate from `consume/1` so an attack that runs for a day produces one mail
  rather than one per burned window.
  """
  @spec alert_allowed?(String.t()) :: boolean()
  def alert_allowed?(identifier) do
    charge("signin:alert", identifier, alert_window(), 1) == :allow
  end

  @doc """
  Hands back a sign-in alert window that was claimed but never used: the
  mail it was claimed for failed to go out. The same reasoning as
  `forget_second_factor_alert/1`.
  """
  @spec forget_alert(String.t()) :: :ok
  def forget_alert(identifier), do: drop("signin:alert", identifier)

  @doc """
  The same, for the mail about a pause that breached-password refusals filled
  (#3437, #3470), keyed on the submitted identifier like `alert_allowed?/1`.

  Its **own** bucket, for the reason `second_factor_alert_allowed?/1` has one:
  a sign-in refused because the password is breached used the *right*
  password, which is the stronger news. Sharing `alert_allowed?/1`'s window
  let the weaker signal silence it, in the order an attack produces them:
  wrong guesses fill the counter and spend the ordinary window; the counter's
  window rolls over; someone spends the address's reset-mail budget at
  `/reset`, so each refusal's own reset mail is over budget; the refusals then
  fill the counter again, and the pause mail that says why found the window
  already spent.

  So an address hears at most one ordinary alert and one breached-pause alert
  per window. The second can only be spent by someone holding the correct
  password of an administrator whose site blocks it. Neither window draws on
  the reset-mail budget.

  Lifted by neither `forgive/1` nor `unlock/1`, like the other alert windows.
  """
  @spec breach_alert_allowed?(String.t()) :: boolean()
  def breach_alert_allowed?(identifier) do
    charge("signin:breach-alert", identifier, alert_window(), 1) == :allow
  end

  @doc "Hands back a breached-pause alert window that was claimed but never used."
  @spec forget_breach_alert(String.t()) :: :ok
  def forget_breach_alert(identifier), do: drop("signin:breach-alert", identifier)

  @doc """
  The same, for the second factor's lockout alert (#728), keyed on the account.

  Its **own** bucket rather than a share of `alert_allowed?/1`'s, and the
  reason is the whole point of that alert: a second-factor lockout means the
  password is known compromised, where a sign-in lockout means someone is
  merely guessing. Sharing would let the weaker signal suppress the stronger
  one for six hours — and it would do so in exactly the sequence an attack
  produces, since guessing the password is what comes first.
  """
  @spec second_factor_alert_allowed?(String.t()) :: boolean()
  def second_factor_alert_allowed?(user_id) do
    charge("2fa:alert", user_id, alert_window(), 1) == :allow
  end

  @doc """
  Hands back an alert window that was claimed but never used.

  `second_factor_alert_allowed?/1` spends the window before the mail is built,
  because a charge is one atomic increment-and-compare and splitting it into a
  check plus a later increment would let two simultaneous refusals both send.
  The cost of that ordering is that anything failing afterwards — a wedged Oban
  queue, a saturated cache, a missing `:email_from` — would swallow the window
  along with the mail, and the owner would hear nothing for six hours about the
  strongest signal this system produces.

  So the caller releases it on failure. Also the seam a test uses to re-arm the
  alert without waiting out a real window.
  """
  @spec forget_second_factor_alert(String.t()) :: :ok
  def forget_second_factor_alert(user_id), do: drop("2fa:alert", user_id)

  @doc """
  Whether another *settings* second-factor alert may go to this user (#757).

  A third bucket, for the same reason `second_factor_alert_allowed?/1` is a
  second one: a weaker signal must not suppress a stronger one, and these three
  are strictly ordered. A sign-in lockout means someone is guessing a password.
  A second-factor lockout at sign-in means they have it. A lockout at
  `/editor/settings` means they are **already inside a session** and are working
  on the second factor — reaching those forms needs no password at all.

  Sharing any of the three would let the earliest event in an attack silence the
  latest, which is exactly the wrong way round.
  """
  @spec settings_second_factor_alert_allowed?(String.t()) :: boolean()
  def settings_second_factor_alert_allowed?(user_id) do
    charge("2fa:settings-alert", user_id, alert_window(), 1) == :allow
  end

  @doc "Hands back a settings-alert window that was claimed but never used."
  @spec forget_settings_second_factor_alert(String.t()) :: :ok
  def forget_settings_second_factor_alert(user_id),
    do: drop("2fa:settings-alert", user_id)

  @doc """
  Whether another `purpose` mail may be sent to this address.

  Consumes budget on every call, including refused ones — a caller asking is a
  caller who was about to send. A refusal is logged: this is the one budget here
  that can withhold something a legitimate user asked for, so it must not be
  silent to the operator (it stays silent to the *requester*, who may be an
  attacker probing for accounts).

  `:invitation` is the platform admins' share of an address only. Every other
  invitation is charged to its site's share (`allow_site_invitation?/2`), so
  no site's sends spend this one.
  """
  @spec allow_mail?(purpose(), String.t()) :: boolean()
  def allow_mail?(purpose, identifier) when purpose in @mail_purposes do
    case charge("mail:#{purpose}", identifier, mail_window(), mail_budget(purpose)) do
      :allow ->
        true

      {:deny, retry_after_ms} ->
        Logger.warning(
          "Suppressed a #{purpose} mail: per-address budget spent, " <>
            "#{div(retry_after_ms, 1000)}s remaining. If this repeats for one " <>
            "address, someone may be denying that account's recovery."
        )

        false
    end
  end

  @doc """
  A `Retry-After` header value, in whole seconds, for a `{:deny, ms}` refusal.

  Rounded **up**, and never below one. `div(ms, 1000)` truncates, so anything
  under a second becomes `Retry-After: 0` — which tells a conforming client to
  retry immediately, straight into another refusal that spends the next window's
  first attempt. Browsers ignore the header, so this only ever cost politeness
  on the browser prompt; the headless second factor (#726) is consumed by
  scripts that honour it.

  Exported so both surfaces round the same way rather than each writing the
  arithmetic out.
  """
  @spec retry_after_seconds(non_neg_integer()) :: pos_integer()
  def retry_after_seconds(retry_after_ms) do
    retry_after_ms
    |> Kernel./(1000)
    |> Float.ceil()
    |> trunc()
    |> max(1)
  end

  @doc """
  The digest this module keys buckets on.

  Exported so anything else keying per-address state agrees byte-for-byte: two
  copies of "trim, downcase, hash" that drift produce two different buckets for
  one address, and the guarantees stated above quietly stop holding.
  """
  @spec digest(String.t()) :: String.t()
  def digest(identifier) do
    identifier
    |> to_string()
    |> String.trim()
    |> String.downcase()
    |> then(&:crypto.hash(:sha256, &1))
    |> Base.encode16(case: :lower)
  end

  @doc false
  # Test seam: the shipped limits, before any config override. Nothing in
  # production reads this — the private accessors below are the effective
  # policy. It exists so a suite can assert on the numbers the threat model
  # states while still overriding them to run (#714).
  @spec defaults() :: keyword()
  def defaults do
    [
      budget: @budget,
      window: @window,
      second_factor_budget: @second_factor_budget,
      second_factor_window: @second_factor_window,
      mail_budget: @mail_budget,
      mail_window: @mail_window,
      unlock_mail_budget: @unlock_mail_budget,
      enrolment_proof_mail_budget: @enrolment_proof_mail_budget,
      confirmation_resend_mail_budget: @confirmation_resend_mail_budget,
      invitation_sender_budget: @invitation_sender_budget,
      invitation_site_mail_budget: @mail_budget,
      invitation_tenant_ceiling: @invitation_tenant_ceiling_shares * @mail_budget,
      passkey_registration_budget: @passkey_registration_budget,
      passkey_registration_window: @passkey_registration_window,
      alert_window: @alert_window
    ]
  end

  @doc false
  # Test seam: forget everything about an identifier, so a suite can assert on a
  # deterministic budget without waiting out a real window.
  #
  # Covers only the buckets keyed on a submitted email address, and of the
  # site invitation buckets only the ceiling: a site's share is keyed on the
  # site as well, so `forget_site_invitation/2` clears it. The two keyed on
  # a user id are a different subject entirely, so they are cleared through
  # `forgive_second_factor/1` and `forget_second_factor_alert/1` rather than
  # folded in here — the alternative deletes a `2fa:<hash of an email>` row that
  # nothing ever writes.
  @spec reset(String.t()) :: :ok
  def reset(identifier) do
    forgive(identifier)
    drop("signin:alert", identifier)
    drop("signin:breach-alert", identifier)

    Enum.each(@mail_purposes, &drop("mail:#{&1}", identifier))
    drop(@tenant_invitation_bucket, KilnCMS.Mail.canonical_mailbox(identifier))
  end

  @doc """
  Forget every budget this module keeps, cluster-wide. Called by a demo reset
  (`KilnCMS.Demo`), where one shared account means one shared failure budget
  that any visitor can spend on purpose; the reset is the moment it is allowed
  to come back.

  Only this module's buckets: the per-IP `KilnCMSWeb.RateLimit` counters that
  share the store are left alone.
  """
  @spec forget_all() :: :ok
  def forget_all, do: ThrottleStore.forget_buckets(@buckets)

  # One atomic increment-and-compare per bucket. Shared rather than copied per
  # bucket so that "the gate *is* the counter" — see the moduledoc — holds by
  # construction for every budget here, present and future. The arity-1 public
  # functions stay, because the per-bucket `@doc` is where the reasoning lives
  # and a public `charge(prefix, …)` would let a call site pick a budget.
  defp charge(bucket, subject, window, budget) do
    case ThrottleStore.hit(bucket, digest(subject), window, budget) do
      {:allow, _count} -> :allow
      {:deny, retry_after_ms} -> {:deny, retry_after_ms}
    end
  end

  defp drop(bucket, subject), do: ThrottleStore.forget(bucket, digest(subject))

  defp budget, do: config(:budget, @budget)
  defp window, do: config(:window, @window)
  defp mail_budget(:sign_in_unlock), do: config(:unlock_mail_budget, @unlock_mail_budget)

  defp mail_budget(:enrolment_proof),
    do: config(:enrolment_proof_mail_budget, @enrolment_proof_mail_budget)

  defp mail_budget(:confirmation_resend),
    do: config(:confirmation_resend_mail_budget, @confirmation_resend_mail_budget)

  defp mail_budget(_purpose), do: config(:mail_budget, @mail_budget)
  defp mail_window, do: config(:mail_window, @mail_window)

  defp invitation_site_mail_budget,
    do: config(:invitation_site_mail_budget, config(:mail_budget, @mail_budget))

  defp invitation_tenant_ceiling,
    do:
      config(
        :invitation_tenant_ceiling,
        @invitation_tenant_ceiling_shares * invitation_site_mail_budget()
      )

  defp alert_window, do: config(:alert_window, @alert_window)
  defp second_factor_budget, do: config(:second_factor_budget, @second_factor_budget)
  defp second_factor_window, do: config(:second_factor_window, @second_factor_window)

  defp passkey_registration_budget,
    do: config(:passkey_registration_budget, @passkey_registration_budget)

  defp passkey_registration_window,
    do: config(:passkey_registration_window, @passkey_registration_window)

  defp config(key, default) do
    :kiln_cms
    |> Application.get_env(__MODULE__, [])
    |> Keyword.get(key, default)
  end
end
