defmodule KilnCMS.Accounts.SignInAlert do
  @moduledoc """
  Tells an account owner, once, that someone is guessing at their credentials.

  Two alerts, for two different pieces of news:

    * `account_locked/1` — the **password** is being guessed at (#478).
      `KilnCMS.Accounts.Preparations.ThrottleSignIn` calls it when an attempt is
      actually refused. The owner is usually the only person who can tell an
      attack from their own forgotten password, and a throttle that stays silent
      hands them a mystery sign-in failure instead.

    * `second_factor_locked/1` — the **second factor** is being guessed at
      (#728), which is much worse news and used to be the silent one.

  ## Why the second one is the louder alarm

  Reaching the second-factor prompt requires a signed pending token, and that
  token is only minted after a **first factor has already succeeded**. So a
  second-factor lockout is not "someone is guessing at your account" — it is
  "someone got in far enough to be asked for a code, and is now working on the
  only thing still in their way".

  `account_locked/1` used to be structurally unable to cover that case. To keep
  grinding codes an attacker must keep minting pending tokens, which means
  re-running the first factor — and that step *succeeds*, so `ThrottleSignIn`
  forgave the sign-in counter every time and it never reached its budget. Net,
  before #728: in the one case where a primary credential was provably in
  someone else's hands, the owner got nothing at all.

  #742 closed that reset, so the sign-in counter now survives a first factor
  that stops at the code prompt and the password alert *can* eventually fire on
  the same attack. It still fires second and says less — the second-factor
  budget is the tighter of the two — so this remains the alert that carries the
  news. What changed is that the older one is no longer silent alongside it.

  ## What the mail may and may not claim

  It is tempting to write "someone has your password", and that is wrong twice
  over. Both matter, because a security mail that names the wrong compromise
  sends the owner to secure the wrong thing:

    * **The first factor is not necessarily the password.**
      `KilnCMSWeb.AuthController.success/4` is the callback for *every*
      registered strategy, so a magic link and an OIDC assertion divert to the
      code prompt exactly as a password does. For those users the compromised
      thing is their **mailbox** or their **identity provider**, and a mail
      telling them to change their Kiln password leaves the actual hole open.
      (The headless gate is password-only — `PendingSignIn.mint_and_hold/4` has one
      caller — but one mail serves both.)

    * **The budget is shared with the settings forms.** Since #727,
      `KilnCMS.Accounts.Changes.ThrottleSecondFactor` charges the same
      `consume_second_factor/1` bucket from `/editor/settings`. So an owner who
      fumbles five codes while regenerating their recovery set, and *then* signs
      in normally, trips this alert with no attacker anywhere — the likeliest
      trigger in practice, and the reason the "if this was you" line is near the
      top rather than buried at the bottom.

  What is always true is the sentence the mail actually leads with: someone
  completed the first step of signing in, and several two-factor codes have
  been refused. The rest is offered as *what to check*, not asserted as fact.

  The two alerts therefore need separate copy, and separate once-per-window
  budgets so the weaker signal cannot suppress the stronger one in exactly the
  order an attack produces them. The breached-pause wordings below get their
  own window for the same reason (#3470).

  ## It must not become the amplifier

  Anyone can name any address at a sign-in form, so every path here is guarded:

    * the address is looked up first, and an address with no account sends
      nothing — the alert exists to warn an owner, and there isn't one;
    * the once-per-window budget (`KilnCMS.Accounts.AccountThrottle.alert_allowed?/1`,
      or `breach_alert_allowed?/1` for the breached wordings) is charged
      **after** the lookup, so a lock against an address that has no account
      yet can't eat the next window's real alert. It is charged *before* the
      mail is built, because the charge is one atomic increment-and-compare
      and two simultaneous refusals must not both send; so when the delivery
      then fails, the window is handed back (`AccountThrottle.forget_alert/1`,
      `forget_breach_alert/1`), and a moment when mail is broken can't eat it
      either;
    * failures are swallowed, `exit`s included. This runs inside a sign-in, and
      an alert that can break authentication is worse than the attack it
      reports. The mail goes through `Mail.enqueue!/1`, which reaches Oban, and
      the branding lookup reaches a Cachex `GenServer.call` — neither is an
      exception when it goes wrong.

  Only the first of those applies to `second_factor_locked/1`, and it does not
  need to: its caller holds a **signed** pending token naming a real user id,
  so there is no attacker-chosen recipient and no address to enumerate. The
  budget and the swallow-everything discipline still apply in full — that one
  runs inside a sign-in attempt too, and it goes one step further: it *releases*
  the window it claimed if the delivery then fails
  (`AccountThrottle.forget_second_factor_alert/1`), so a wedged queue costs one
  mail rather than six hours of them.

  ## A pause made of breached-password refusals (#3437)

  An administrator's sign-in refused because the password is in a known breach
  (`KilnCMS.Accounts.Preparations.CheckBreachedPasswordAtSignIn`) is charged to
  the sign-in counter like any attempt, so it can fill the budget. Those
  attempts used the *right* password, and the usual copy below ("have not
  succeeded", an unlock link) would send the owner the wrong way. So the
  refusal notes itself (`AccountThrottle.note_sign_in_block/1`), and
  `account_locked/2` takes the cause `AccountThrottle.sign_in_pause_cause/1`
  reads:

    * `:none` - the usual mail, unchanged;
    * `:blocks_only` - every counted attempt was such a refusal: the mail says
      the attempts used the current password, which is in a known breach, and
      that choosing a new one lifts the pause;
    * `:some_blocks` - some were: the same, and that the others did not
      complete a sign-in.

  Both breached wordings link `/reset` bare and carry no unlock link, no IP and
  no count. Neither is withheld for its cause: each refusal's own reset mail
  shares the reset-mail budget with the anonymous `/reset` form, so someone who
  spends that budget first would otherwise leave the owner with no word that
  their current password is in someone else's hands.

  They spend their own window (`AccountThrottle.breach_alert_allowed?/1`,
  #3470), not the usual mail's. Sharing one let wrong guesses spend it first,
  and the breached pause that followed sent nothing for six hours. An address
  therefore hears at most one usual alert and one breached-pause alert per
  window; the second needs an administrator's correct password to spend. A
  breached-pause mail does not spend the usual window either, so guessing
  that starts after it is still news.

  The tally and the counter are separate rows on the same window, so a
  forgiveness or a window boundary between the two reads can move the answer
  between the breached wordings, or to the usual mail; never to silence.

  ## Why `account_locked/1`'s copy says "attempts", never "your password"

  It used to be able to say the password had not been used successfully, because
  the counter only ever reached its budget on failed passwords. Since #742 it
  also reaches it on *successful* passwords that stopped at the code prompt — so
  for a 2FA account the password may well have been used, repeatedly, and the
  old sentence was exactly backwards.

  What both cases share is that no attempt **completed** a sign-in, because a
  completed one clears the counter. That is what the mail claims, and it is
  scoped to those attempts rather than to the window: a user who signs in
  successfully and then abandons the code prompt ten times has completed one,
  minutes earlier, and the mail must not tell them otherwise.

  It also means an owner can now trigger this mail about themselves — spend the
  second-factor budget, retry the password while locked out, and the first-factor
  counter fills with attempts that cannot complete. The copy has to read sanely
  for that person too, which is the other reason it describes rather than
  accuses.

  The mail names no attacker detail — not the source IP, not the attempt count.
  Those come from the request, and echoing request-controlled data into an email
  an attacker can trigger is how a throttle alert becomes a phishing channel. It
  also doesn't promise a duration: the lock runs to the end of a fixed window, so
  any number it quoted would be an overstatement.
  """
  use KilnCMSWeb, :verified_routes

  import Swoosh.Email

  require Ash.Query
  require Logger

  alias KilnCMS.Accounts.AccountThrottle
  alias KilnCMS.Accounts.User
  alias KilnCMS.Mail

  @pause_causes [:none, :some_blocks, :blocks_only]

  @doc """
  Mail the owner of `identifier` that their account is being guessed at, unless
  one already went out this window. Always returns `:ok`.

  `cause` is what filled the sign-in counter
  (`AccountThrottle.sign_in_pause_cause/1`, #3437) and picks the wording; see
  the moduledoc. `:none` spends the usual alert window; the breached causes
  spend their own (#3470).
  """
  @spec account_locked(String.t(), AccountThrottle.pause_cause()) :: :ok
  def account_locked(identifier, cause \\ :none) when cause in @pause_causes do
    with %User{} = user <- lookup(identifier),
         true <- alert_window_allowed?(cause, identifier) do
      release_alert_on_failure(cause, identifier, fn -> deliver(user, cause) end)
    end

    :ok
  rescue
    error ->
      Logger.warning("Sign-in alert failed: #{Exception.message(error)}")
      :ok
  catch
    # A saturated cache or a wedged Oban queue exits rather than raising, and an
    # exit here would 500 a sign-in that should have returned a generic 401.
    :exit, reason ->
      Logger.warning("Sign-in alert exited: #{inspect(reason)}")
      :ok

    # `release_alert_on_failure/3` re-raises any kind, a throw included; like
    # `second_factor_locked/1`, a throw must not 500 the sign-in either.
    thrown ->
      Logger.warning("Sign-in alert threw: #{inspect(thrown)}")
      :ok
  end

  @doc """
  Mail `user` that someone who already has their password is guessing at their
  second factor, unless one already went out this window. Always returns `:ok`.

  Takes the user rather than an address because both callers already hold one,
  resolved from a signed token — see the moduledoc on why that removes the
  enumeration guard `account_locked/1` needs.

  The refusal is logged whether or not the mail goes, and whether or not it
  succeeds. A lockout here is the strongest signal this system produces about a
  specific account, and it must not be visible only to whoever happens to read
  their mail.
  """
  @spec second_factor_locked(User.t()) :: :ok
  def second_factor_locked(%User{} = user) do
    if AccountThrottle.second_factor_alert_allowed?(user.id) do
      # At `:warning` because it happens once per window, not once per refused
      # request. Logging every refusal would hand an attacker who is already
      # sending requests as fast as they can a matching stream of log lines.
      Logger.warning(
        "Second-factor budget spent for user #{user.id}: someone past the first factor is " <>
          "failing codes. Alerting the owner."
      )

      release_on_failure(user, fn -> deliver_second_factor(user) end)
    else
      # Suppression must not be silent to the operator, even while it stays
      # silent to the owner — the same rule `allow_mail?/2` follows.
      Logger.info("Suppressed a second-factor alert for user #{user.id}: one already sent.")
    end

    :ok
  rescue
    error ->
      Logger.warning("Second-factor alert failed: #{Exception.message(error)}")
      :ok
  catch
    :exit, reason ->
      Logger.warning("Second-factor alert exited: #{inspect(reason)}")
      :ok

    thrown ->
      Logger.warning("Second-factor alert threw: #{inspect(thrown)}")
      :ok
  end

  # A caller that is not a loaded user must not raise past this module's
  # handlers — a head-clause failure happens *before* the implicit `try` and
  # would 500 the sign-in this is reporting on. Nothing reaches it today; both
  # gates resolve a real record from a signed token.
  def second_factor_locked(_other), do: :ok

  @doc """
  Mail `user` that someone **using their signed-in session** is failing codes at
  the two-factor settings forms, unless one already went out this window.
  Always returns `:ok`.

  A third sibling rather than a reuse of `second_factor_locked/1`, because what
  happened is different in a way the copy has to carry. Reaching
  `/editor/settings` needs a live session, not a password — so this is not
  "someone signed in with your password", and "change your password" is not the
  first thing to do. Someone is already inside the account and is working on the
  second factor; the first move is to end their session.

  It is also a stronger reason to alert than either sign-in case, because there
  is no other symptom: a stolen session produces no failed sign-ins for the
  owner to notice.
  """
  @spec settings_second_factor_locked(User.t()) :: :ok
  def settings_second_factor_locked(%User{} = user) do
    if AccountThrottle.settings_second_factor_alert_allowed?(user.id) do
      Logger.warning(
        "Settings second-factor budget spent for user #{user.id}: someone with a live " <>
          "session is failing codes at the 2FA settings forms. Alerting the owner."
      )

      release_settings_alert_on_failure(user, fn -> deliver_settings_second_factor(user) end)
    else
      Logger.info(
        "Suppressed a settings second-factor alert for user #{user.id}: one already sent."
      )
    end

    :ok
  rescue
    error ->
      Logger.warning("Settings second-factor alert failed: #{Exception.message(error)}")
      :ok
  catch
    :exit, reason ->
      Logger.warning("Settings second-factor alert exited: #{inspect(reason)}")
      :ok

    thrown ->
      Logger.warning("Settings second-factor alert threw: #{inspect(thrown)}")
      :ok
  end

  # Same reasoning as `second_factor_locked/2`'s catch-all: this runs inside an
  # `Ash.Changeset` build, so a head-clause failure would break the changeset
  # rather than the alert.
  def settings_second_factor_locked(_other), do: :ok

  defp release_settings_alert_on_failure(user, fun) do
    fun.()
  rescue
    error ->
      AccountThrottle.forget_settings_second_factor_alert(user.id)
      reraise error, __STACKTRACE__
  catch
    kind, reason ->
      AccountThrottle.forget_settings_second_factor_alert(user.id)
      :erlang.raise(kind, reason, __STACKTRACE__)
  end

  defp deliver_settings_second_factor(user) do
    site = site_name()

    deliver(
      user,
      "Two-factor settings changes blocked on your #{site} account",
      settings_second_factor_body(site)
    )
  end

  # Deliberately not a variation on `second_factor_body/1`. That mail is about
  # someone getting *in*; this one is about someone already being in. So the
  # benign explanation stays first (the likeliest trigger is still the owner
  # fumbling their own codes), but the "if it wasn't you" branch names a
  # different fact and a different first action.
  defp settings_second_factor_body(site) do
    site = escape(site)
    settings = url(~p"/editor/settings")
    reset = url(~p"/reset")

    """
    <p>Several two-factor codes were refused on the security settings of your #{site}
    account. Those changes are paused briefly.</p>
    <p><strong>If that was you</strong> — turning two-factor off, regenerating your
    recovery codes, or confirming a new authenticator — nothing is wrong. Wait a few
    minutes and try again.</p>
    <p><strong>If it wasn't you</strong>, this is different from a failed sign-in.
    Those settings can only be reached from a browser that is <em>already signed in</em>
    as you. That means someone has a live session on your account and is trying to
    remove or re-key its second factor.</p>
    <p>What to do, in this order:</p>
    <ul>
      <li><a href="#{reset}">Change your password</a>. This also signs out every other
      session, including theirs — that is the part that matters here.</li>
      <li>Then check your <a href="#{settings}">security settings</a>: confirm two-factor
      is still on, and regenerate your recovery codes if you are unsure of them.</li>
      <li>If you did not start this and cannot explain it, tell whoever administers this
      site.</li>
    </ul>
    """
  end

  # Which window an `account_locked/2` mail spends: the usual one for guessing,
  # its own for a pause breached-password refusals filled (#3470).
  defp alert_window_allowed?(:none, identifier), do: AccountThrottle.alert_allowed?(identifier)

  defp alert_window_allowed?(_breached, identifier),
    do: AccountThrottle.breach_alert_allowed?(identifier)

  defp forget_alert_window(:none, identifier), do: AccountThrottle.forget_alert(identifier)

  defp forget_alert_window(_breached, identifier),
    do: AccountThrottle.forget_breach_alert(identifier)

  defp release_alert_on_failure(cause, identifier, fun) do
    fun.()
  rescue
    error ->
      forget_alert_window(cause, identifier)
      reraise error, __STACKTRACE__
  catch
    kind, reason ->
      forget_alert_window(cause, identifier)
      :erlang.raise(kind, reason, __STACKTRACE__)
  end

  # Give the window back if the mail never got out, so the next refusal can try
  # again rather than being told one already went.
  defp release_on_failure(user, fun) do
    fun.()
  rescue
    error ->
      AccountThrottle.forget_second_factor_alert(user.id)
      reraise error, __STACKTRACE__
  catch
    kind, reason ->
      AccountThrottle.forget_second_factor_alert(user.id)
      :erlang.raise(kind, reason, __STACKTRACE__)
  end

  defp lookup(identifier) do
    # authorize?: false — a refused sign-in, so there is no actor. The row
    # only addresses the alert mail; the caller's response never depends on
    # whether it was found (enumeration-safe).
    User
    |> Ash.Query.filter(email == ^String.trim(identifier))
    |> Ash.read_one(authorize?: false)
    |> case do
      {:ok, %User{} = user} -> user
      _other -> nil
    end
  end

  # One envelope for both alerts. Their *copy* is deliberately separate — see
  # the moduledoc — but "which address, whose branding, which sender" is the
  # same question with the same answer, and two copies of it is two places for
  # the org-vs-operator branding rule below to drift.
  defp deliver(user, subject_line, html) do
    new()
    |> from(Application.fetch_env!(:kiln_cms, :email_from))
    |> to(to_string(user.email))
    |> subject(subject_line)
    |> html_body(html)
    |> Mail.enqueue!(user_id: user.id)
  end

  # Users are global (they hold memberships, not an `org_id`), and the sign-in
  # that triggered this may have been aimed at any site — so both alerts wear
  # the operator's own branding, like the reset mail on the read-based path.
  defp site_name, do: KilnCMS.Branding.for_org(nil).site_name

  defp deliver(user, :none) do
    site = site_name()
    deliver(user, "Unusual sign-in activity on your #{site} account", body(site))
  end

  defp deliver(user, cause) when cause in [:some_blocks, :blocks_only] do
    site = site_name()

    deliver(
      user,
      "Sign-in paused on your #{site} account: choose a new password",
      breached_pause_body(escape(site), cause)
    )
  end

  # The unlock page (#2250) is linked bare, never with a token: this mail goes
  # out on a lockout anyone can cause, and a token in it would be a link minted
  # on an attacker's schedule. The page mails one on the owner's own request.
  defp body(site) do
    site = escape(site)
    url = url(~p"/reset")
    unlock = url(~p"/sign-in/unlock")

    """
    <p>Repeated sign-in attempts to your #{site} account have not succeeded.</p>
    <p>Sign-in for this account is paused briefly. If that was you, nothing is wrong —
    wait a few minutes and try again, or reset your password:</p>
    <p><a href="#{url}">#{url}</a></p>
    <p>Or have a link emailed to you that lifts the pause:
    <a href="#{unlock}">#{unlock}</a></p>
    <p>If it wasn't you, none of those attempts completed a sign-in. Resetting your
    password, and turning on two-factor authentication or a passkey, will end them.</p>
    """
  end

  # The pause filled, at least in part, with sign-ins refused because the
  # password is breached (#3437). Those attempts used the right password, so
  # "have not succeeded" and the unlock link would both mislead: lifting the
  # pause gets the owner nowhere while the password is refused. The fix is a
  # new password, which lifts the pause too. `/reset` is linked bare, never
  # with a token, for the same reason as the unlock page above.
  defp breached_pause_body(site, :blocks_only) do
    reset = url(~p"/reset")

    """
    <p>Sign-in to your #{site} account is paused briefly after repeated attempts that
    used your current password, which appears in a known data breach, so administrators
    can't sign in with it any more.</p>
    <p>Choose a new password; this also lifts the pause:</p>
    <p><a href="#{reset}">#{reset}</a></p>
    <p>If this wasn't you, someone else knows your password: change it now.</p>
    """
  end

  defp breached_pause_body(site, :some_blocks) do
    reset = url(~p"/reset")

    """
    <p>Sign-in to your #{site} account is paused briefly after repeated attempts.</p>
    <p>Some of them used your current password, which appears in a known data breach, so
    administrators can't sign in with it any more.</p>
    <p>Choose a new password; this also lifts the pause:</p>
    <p><a href="#{reset}">#{reset}</a></p>
    <p>The others did not complete a sign-in. If none of this was you, someone else knows
    your password: change it now.</p>
    """
  end

  defp escape(text), do: text |> Phoenix.HTML.html_escape() |> Phoenix.HTML.safe_to_string()

  defp deliver_second_factor(user) do
    site = site_name()

    deliver(
      user,
      "Two-factor sign-in blocked on your #{site} account",
      second_factor_body(site)
    )
  end

  # Deliberately not a variation on `body/1`. That mail describes attempts that
  # did not succeed; the whole premise here is that one of them did.
  #
  # Equally deliberately, it does not say "someone has your password". See the
  # moduledoc — the first factor may have been a magic link or an SSO
  # assertion, and the shared budget means the likeliest trigger of all is the
  # owner themselves fumbling codes in their own settings. So the mail states
  # what is known, puts the benign explanation second where a worried reader
  # will actually reach it, and offers the rest as a checklist.
  defp second_factor_body(site) do
    site = escape(site)
    reset = url(~p"/reset")
    settings = url(~p"/editor/settings")

    """
    <p>Someone completed the first step of signing in to your #{site} account, and then
    several two-factor codes were refused. Sign-in for this account is paused briefly.</p>
    <p><strong>If that was you</strong> — a code mistyped a few times, an authenticator
    whose clock has drifted, or codes entered on your settings page — nothing is wrong.
    Wait a few minutes and try again.</p>
    <p><strong>If it wasn't you</strong>, someone else got past your first step. That
    means whatever you sign in with is in their hands — your password, or the mailbox
    that receives your sign-in links, or your single sign-on account. Your two-factor app
    itself is fine and does not need changing.</p>
    <p>What to do:</p>
    <ul>
      <li>Change your password: <a href="#{reset}">#{reset}</a></li>
      <li>If you sign in with a link by email, or through single sign-on, secure that
      account too — changing your #{site} password alone would not close it.</li>
      <li>Generate a fresh set of recovery codes:
      <a href="#{settings}">#{settings}</a></li>
    </ul>
    """
  end
end
