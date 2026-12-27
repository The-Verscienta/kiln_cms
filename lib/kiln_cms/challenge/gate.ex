defmodule KilnCMS.Challenge.Gate do
  @moduledoc """
  Decides whether a password sign-in or a registration needs a
  human-verification challenge, and whether the one it carries passes (#2249).

  Called from the actions — `KilnCMS.Accounts.Preparations.ThrottleSignIn` and
  `KilnCMS.Accounts.Changes.RequireRegistrationChallenge` — so every door is
  covered by one check: the sign-in LiveView, the no-JavaScript form POST and
  `POST /api/auth/sign_in` (when the operator turned `api_sign_in` on; see
  `KilnCMS.Challenge.api_sign_in_setting/0` for its default).

  ## Spend a free attempt, never the budget

  Each axis has a small allowance of attempts that need no challenge, and an
  attempt spends one with a single atomic increment-and-compare
  (`KilnCMS.Accounts.ThrottleStore.hit/5`) — so a simultaneous burst at the
  start of a window cannot all read "under the threshold" and skip the
  challenge together. Spending an allowance only decides whether a challenge is
  asked for. A sign-in refused for want of one never reaches
  `AccountThrottle.consume/1`: it costs the account's budget nothing and pays
  no bcrypt. Otherwise an attacker who never solves a challenge could still
  spend a victim's sign-in budget, and the challenge would have become the
  lockout it exists to replace. `consume/1` stays the only thing that admits.

  ## When a sign-in needs one

  `:adaptive` asks for a challenge once either allowance is spent
  (`KilnCMS.Challenge.threshold/1`), or while there is crowd pressure:

    * **account** — `account_threshold` attempts on the *submitted* address in
      the account budget's window, cleared by any completed sign-in
      (`AccountThrottle.forgive/1`). Keyed on what was typed, never on a
      resolved account, so an address with no account is asked exactly when one
      with an account would be: the challenge is no oracle for which addresses
      exist. The browser counts every attempt on the address, from anywhere.
      The API sign-in counts it per address **and** client range
      (`AccountThrottle.spend_free_api_attempt/3`), so failures from one
      range do not make an app signing people in from another range draw a
      widget it may have no way to show; a sign-in completed from a range
      clears that range's count (`forgive_sign_in/2`). Every attempt still
      counts towards the browser's account-wide allowance, and the API
      sign-in asks too once that account-wide count passes
      `api_account_ceiling` (10), so rotating ranges cannot spend the
      account's own budget (`AccountThrottle`, 20 a window across every
      door) unchallenged.
    * **client address** — `ip_threshold` attempts from the caller's address,
      read from the request context every door attaches
      (`KilnCMS.Security.AuthEvents`), and counted per
      `KilnCMS.Security.Cidr.client_range/1`: the address itself for IPv4 (an
      IPv4-mapped address folded first) and its `/64` for IPv6, one client
      per range. A sign-in whose password was right hands back a unit in
      the current window (`record_sign_in_success/1`), so in effect it counts the range's
      failures, and an office behind one address is not challenged for its
      own successful sign-ins. A success hands back only the unit its own
      attempt reserved (an attempt on the exempt API door reserves none),
      and nothing once the range has failed `ip_threshold` times in the
      window.
    * **crowd pressure** — one of two signals from
      `KilnCMS.Accounts.SignInVelocity`, neither of which reads the address
      typed:
      * *client network*: `network_pressure/1`, the caller's network has
        failed sign-ins on `network_challenge` (10) different addresses in its
        window that none of them has since resolved. Read on the browser
        sign-in, and on the API sign-in from an IPv6 client while
        `api_sign_in` is on. Not from an IPv4 client: a `/24` is often shared
        (a cloud host's range, carrier-grade NAT), so a neighbour's failures
        could make every app signing people in from it ask for a widget it
        cannot show. An IPv6 `/56` is usually one customer, and rotating
        addresses inside it is cheap;
      * *installation*: `instance_pressure/0`, failed sign-ins across the
        whole installation are past the platform alert's thresholds. Read on
        the browser sign-in only: a headless client usually cannot draw the
        widget, and anyone who keeps the installation's failures up could
        otherwise make every app that signs people in through the API ask.

      A browser whose known-device cookie (`KilnCMS.Accounts.KnownDevice`)
      vouches for the address typed, on this site, is not asked for crowd
      pressure: it has completed a sign-in to that account before. The
      cookie lifts nothing else — the account and address allowances and the
      account's budget hold it like any other browser — and it is opened only
      under pressure, whatever the address: the work depends on whether a
      cookie is present, never on the address typed.

  All of it applies only where this gate does at all (a usable provider):
  with none, crowd pressure is counted and alerted on, and asks nothing.

  The address axis counts in a new key format (one key per range), so its
  counts start at zero in the window this version is deployed in.

  ## Failing open, and where that stops

  A refusal the provider gave is final. Only "the provider could not be
  asked" may admit an attempt, and only within a bound:

    * sign-in: open until the account's own budget (`AccountThrottle`, 20 a
      window) refuses, which happens anyway after this; and closed once the
      client address has failed `ip_closed_after` times (20 by default) in the
      window — an attacker cannot ride an outage past either.
    * registration: open, bounded by the per-address `:register` bucket
      `ThrottleRegistration` has already applied.

  A check that this node could not run (`{:overloaded, reason}`, see
  `KilnCMS.Challenge`) is not the provider failing, so it admits nothing: the
  attempt is refused as `:unavailable`, whatever the failure count, with the
  decision `:overloaded`. Two exceptions get the bounded treatment above
  instead:

    * an outage window that was already open when the check began. An
      attempt with no token would get the bounded treatment, so this one
      gets exactly the same;
    * an attempt asked for a challenge by crowd pressure alone, with neither
      the account's nor the address's allowance spent. Refusing it would turn
      a node too busy to run the check into a refusal of every sign-in during
      pressure, which a caller can keep up; admitting it within
      `ip_closed_after` and the account's budget gives up nothing the two
      allowances held before crowd pressure was read.

  A missing token is a refusal — unless this node has just seen the provider
  fail (`KilnCMS.Challenge.outage?/0`). Then the widget most likely could not
  load at all, and the attempt gets the same bounded treatment as a token the
  provider could not check; anything else would refuse the legitimate visitor
  with nothing to submit while admitting an attacker who submits junk. When
  nothing has seen it fail yet, the attempt may ask the provider whether it
  is up (`KilnCMS.Challenge.probe_outage/1`, at most once per node per
  interval) and is decided by that answer — never for a client address past
  `ip_closed_after`.

  ## Public forms

  `form/3` decides a submission to a form that asks for a challenge
  (`KilnCMS.Challenge.form_required?/2`), with the provider and keys of the
  form's site (`KilnCMS.Challenge.SiteSettings`). A form is not an account: nothing is
  locked out and nothing is spent, so the question is only what to do with
  the submission. One rule for the browser route and the JSON API:

    * **passed** — accepted as `:passed`.
    * **no token** — *held*: stored, but scored as spam, so nobody is mailed,
      no webhook fires and no experiment counts it. A visitor whose widget
      could not load still reaches the inbox, and a script that never ran the
      widget gets nowhere. Also during an outage: a missing token is never
      admitted on the provider's say-so.
    * **the provider could not answer** — held too (`:unavailable`). The data
      is kept for review rather than refused, but an outage — which a caller
      can provoke with a burst of junk — never opens a way past the check.
      Held the same way when this node could not run the check, and when the
      site's own settings or secret cannot be used.
    * **solved on another host** — held (`:wrong_host`), and logged at most
      once a minute naming the host the provider reported. Almost always a
      headless site the operator has not listed in `CHALLENGE_HOSTNAMES`, so
      it is kept rather than refused. With a site's own keys, another site of
      this deployment is another host too. The host the request named plays no
      part (`KilnCMS.Challenge.hostname_allowed?/2`).
    * **any other refusal** (invalid, expired, malformed, a token for another
      action) — refused: the visitor gets the form back to try again.
  """

  require Logger

  alias KilnCMS.Accounts.AccountThrottle
  alias KilnCMS.Accounts.KnownDevice
  alias KilnCMS.Accounts.SignInVelocity
  alias KilnCMS.Accounts.ThrottleStore
  alias KilnCMS.Challenge
  alias KilnCMS.Challenge.SiteSettings
  alias KilnCMS.Challenge.UnusableSettings
  alias KilnCMS.Security.Cidr
  alias KilnCMS.Security.Recorder

  # Failed sign-ins per client address, for where an outage stops admitting.
  @sign_in_ip_bucket "challenge:signin_ip"
  # Sign-ins per client address that needed no challenge, reserved before the
  # password is checked and handed back when it succeeds.
  @free_ip_bucket "challenge:free_signin_ip"
  @register_ip_bucket "challenge:register_ip"

  # Set in the action's context when `sign_in_reserving/3` reserved a unit of
  # `@free_ip_bucket`, so `record_sign_in_success/1` hands back only what was
  # reserved.
  @reserved_key :kiln_challenge_free_ip_reserved

  # The failure counter is never a gate, so its limit only has to be out of
  # reach: `hit/5` admits up to it and the count is all that is read.
  @count_only 1_000_000_000

  @type verdict :: :ok | {:refuse, KilnCMS.Accounts.Errors.ChallengeRequired.reason()}

  @typedoc "What a form submission records about its check (`FormSubmission.challenge`)."
  @type form_outcome :: :passed | :missing | :wrong_host | :unavailable

  @type form_verdict :: :not_required | {:accept, form_outcome()} | {:refuse, :failed}

  @doc """
  The verdict for a submission to `form` carrying `token` (see "Public
  forms" above). `:not_required` when the form does not ask for a challenge
  now — the provider is never called. `opts`: `:remote_ip`.

  Call it only for a submission that is otherwise acceptable: a tripped
  honeypot or a field error must not spend the token or a provider call.
  """
  @spec form(map(), term(), keyword()) :: form_verdict()
  def form(form, token, opts \\ []) do
    checked_at = DateTime.utc_now()
    config = SiteSettings.for_form(form)

    cond do
      not Challenge.form_required?(config, form) ->
        :not_required

      # The site's own settings cannot be used: nobody to ask, and no widget was
      # drawn, so there is nothing the visitor could have done.
      config.held != nil ->
        if config.held == :provider_gone,
          do: UnusableSettings.record(form, :provider_gone, checked_at)

        decided({:accept, :unavailable}, :form, :unavailable)

      true ->
        verify_form(form, config, token, checked_at, opts)
    end
  end

  @doc """
  Tells the site's admins (#4017) when `form`'s files are refused because the
  provider its site chose is gone. Such a form takes no file
  (`KilnCMS.Forms.Uploads.human_check_enforced?/1`), so a submission refused
  for that never reaches `form/3`. Does nothing when files are off for any
  other reason.
  """
  @spec files_refused(map()) :: :ok
  def files_refused(%{challenge: :always} = form) do
    checked_at = DateTime.utc_now()

    if SiteSettings.for_form(form).held == :provider_gone,
      do: UnusableSettings.record(form, :provider_gone, checked_at)

    :ok
  end

  def files_refused(_form), do: :ok

  defp verify_form(form, config, token, checked_at, opts) do
    {result, hostname} =
      Challenge.verify_reporting(config, token, :form,
        hostname?: hostname_check(config),
        remote_ip: Keyword.get(opts, :remote_ip)
      )

    verdict = form_verdict(result)
    if verdict == {:accept, :wrong_host}, do: wrong_host_logged(config, hostname)

    if reason = unusable(config, result),
      do: UnusableSettings.record(form, reason, checked_at)

    decided(verdict, :form, form_decision(verdict))
  end

  # A fault in the site's own settings that lasts until someone changes them
  # (#4017). Not an outage, a check this node could not run, a row that could
  # not be read or keys that had just been changed, which pass by themselves;
  # and never the operator's keys, which are not the site's to fix.
  defp unusable(%{source: {:site, _org_id}}, {:error, {:unavailable, :secret_unreadable}}),
    do: :secret_unreadable

  defp unusable(%{source: {:site, _org_id}}, {:error, {:unavailable, :not_configured}}),
    do: :secret_refused

  defp unusable(_config, _result), do: nil

  defp form_decision({:accept, outcome}), do: outcome
  defp form_decision({:refuse, :failed}), do: :failed

  defp form_verdict(:ok), do: {:accept, :passed}
  defp form_verdict({:error, :missing}), do: {:accept, :missing}
  defp form_verdict({:error, :hostname_mismatch}), do: {:accept, :wrong_host}
  defp form_verdict({:error, {:unavailable, _reason}}), do: {:accept, :unavailable}
  defp form_verdict({:error, {:overloaded, _reason}}), do: {:accept, :unavailable}
  defp form_verdict({:error, _refusal}), do: {:refuse, :failed}

  defp wrong_host_logged(%{source: {:site, org_id}}, hostname) do
    SiteSettings.log_once(
      org_id,
      :wrong_host,
      "a form submission's token was solved on #{inspect(hostname)}, which is not one of the " <>
        "site's hosts; it was held as spam. If that is the site's own headless front end, add " <>
        "it to CHALLENGE_HOSTNAMES."
    )
  end

  defp wrong_host_logged(_operator, hostname) do
    allowed =
      try do
        match?(
          {:allow, _},
          ThrottleStore.Local.hit(:challenge_form_wrong_host_logged, :timer.minutes(1), 1)
        )
      rescue
        ArgumentError -> true
      end

    if allowed do
      Logger.warning(
        "A form submission's human-verification token was solved on " <>
          "#{inspect(hostname)}, which this deployment does not serve; it was held as spam. " <>
          "If that is your own site, add it to CHALLENGE_HOSTNAMES."
      )
    end
  end

  @doc """
  The verdict for a password sign-in on `identifier` carrying `token`, from
  the action's `context`.

  Each axis spends one of its free attempts with an atomic increment-and-compare
  (`AccountThrottle.spend_free_attempt/2`, and `ThrottleStore.hit/5` on the
  client address), so a simultaneous burst cannot all slip under a threshold
  together: at most the threshold's worth skip the challenge. Spending a free
  attempt only decides whether a challenge is asked for — the account's own
  budget is still charged only for an attempt the challenge admits.
  """
  @spec sign_in(map(), String.t() | nil, term()) :: verdict()
  def sign_in(context, identifier, token) do
    {verdict, _reservation} = sign_in_reserving(context, identifier, token)
    verdict
  end

  @doc """
  `sign_in/3`, also returning the context the action carries on to its
  `record_sign_in_success/1`: whether this attempt reserved a unit of the
  client address's free attempts, `true` or `false`, so a success hands
  back only what was reserved.

  Crowd pressure (see "When a sign-in needs one") is read on every attempt
  the gate applies to, whatever the account and address axes say, so the
  work it does never depends on the address typed. It decides only when
  neither axis already asked for a challenge.
  """
  @spec sign_in_reserving(map(), String.t() | nil, term()) :: {verdict(), map()}
  def sign_in_reserving(context, identifier, token) do
    config = Challenge.config()

    if applies?(config, context) do
      ip = client_ip(context)
      range = client_range(ip)

      account = identifier && spend_free_account(context, identifier, range)
      address = range && spend_free_ip(range)
      reservation = %{@reserved_key => address != nil}
      crowd = crowd_pressure(config, context, identifier)

      verdict =
        if account == :spent or address == :spent,
          do: verify_sign_in(config, ip, range, token, false),
          else: crowd_verdict(crowd, config, ip, range, token)

      {verdict, reservation}
    else
      {:ok, %{@reserved_key => false}}
    end
  end

  # Neither allowance asked for a challenge, so crowd pressure decides, and
  # its telemetry says why only here, where it is the reason.
  defp crowd_verdict({:challenge, axis}, config, ip, range, token) do
    SignInVelocity.emit(%{event: pressure_event(axis)})
    verify_sign_in(config, ip, range, token, true)
  end

  defp crowd_verdict({:known_device, axis}, _config, _ip, _range, _token) do
    SignInVelocity.emit(%{event: :known_device, axis: axis})
    decided(:ok, :sign_in, :not_required)
  end

  defp crowd_verdict(:none, _config, _ip, _range, _token),
    do: decided(:ok, :sign_in, :not_required)

  # The account axis. The browser counts the address typed, whoever sends it.
  # The API sign-in counts it per client range as well (`api_sign_in` on, or
  # the gate would not apply), so failures from one range do not make another
  # range's API sign-ins to the same address ask for a challenge. The
  # account-wide count is charged by both doors either way, so what the browser
  # sees is what it saw before.
  #
  # Per range alone, rotating ranges would get three free attempts from each
  # and could spend the account's whole budget (`AccountThrottle`, 20) without
  # meeting a challenge, which pauses the account. So the API sign-in also
  # asks once the account-wide count passes `api_account_ceiling` (10).
  defp spend_free_account(context, identifier, range) do
    free = Challenge.threshold(:account)

    if is_binary(range) and surface(context) == :api do
      account_wide =
        AccountThrottle.spend_free_attempt(identifier, Challenge.threshold(:api_account_ceiling))

      per_range = AccountThrottle.spend_free_api_attempt(identifier, range, free)
      if :spent in [account_wide, per_range], do: :spent, else: :free
    else
      AccountThrottle.spend_free_attempt(identifier, free)
    end
  end

  # Whether the client network or the whole installation is under pressure,
  # and if so whether this browser's known-device cookie lifts it for the
  # address typed. The cookie is opened only under pressure, and pressure is
  # read without the address, so whether it is opened never depends on it.
  defp crowd_pressure(config, context, identifier) do
    case pressure_axis(config, context) do
      nil ->
        :none

      axis ->
        if known_device?(context, identifier),
          do: {:known_device, axis},
          else: {:challenge, axis}
    end
  end

  defp pressure_axis(config, context) do
    cond do
      network_pressure_read?(config, context) -> :network
      instance_pressure_read?(context) -> :instance
      true -> nil
    end
  end

  defp pressure_event(:network), do: :network_pressure
  defp pressure_event(:instance), do: :instance_pressure

  # The network axis is read on the browser sign-in, and on the API sign-in
  # from an IPv6 client while `api_sign_in` is on. A door that names neither
  # never reads it.
  defp network_pressure_read?(config, context) do
    (browser?(context) or (api_door?(config, context) and ipv6_client?(context))) and
      SignInVelocity.network_pressure(context) == :challenge
  end

  # An IPv4-mapped address is the IPv4 client it wraps.
  defp ipv6_client?(context) do
    case client_ip(context) do
      ip when is_binary(ip) ->
        case :inet.parse_address(String.to_charlist(ip)) do
          {:ok, {0, 0, 0, 0, 0, 0xFFFF, _high, _low}} -> false
          {:ok, address} -> tuple_size(address) == 8
          {:error, _invalid} -> false
        end

      nil ->
        false
    end
  end

  # Installation-wide pressure is the browser sign-in's alone: a headless
  # client usually cannot draw the widget, and anyone who keeps the
  # installation's failures up could otherwise make every API sign-in ask.
  defp instance_pressure_read?(context) do
    browser?(context) and SignInVelocity.instance_pressure() == :challenge
  end

  defp api_door?(%Challenge.Config{api_sign_in: true}, context),
    do: match?(%{surface: :api}, challenge_context(context))

  defp api_door?(_config, _context), do: false

  defp known_device?(context, identifier) do
    KnownDevice.vouches?(known_device_cookie(context), identifier, org_id(context), secret())
  end

  defp known_device_entries?(context) do
    KnownDevice.entries?(known_device_cookie(context), org_id(context), secret())
  end

  defp known_device_cookie(context), do: challenge_context(context)[:known_device_cookie]

  defp org_id(context) when is_map(context) do
    case Map.get(context, Recorder.tenant_key()) do
      org_id when is_binary(org_id) -> org_id
      _none -> nil
    end
  end

  defp org_id(_context), do: nil

  # The endpoint's, which the cookie is encrypted under. Read here rather than
  # carried in the context, which the sign-in page's LiveView session holds.
  defp secret, do: KilnCMSWeb.KnownDeviceCookie.secret_key_base()

  defp verify_sign_in(config, ip, range, token, crowd_only?) do
    ip_failures =
      if range, do: ThrottleStore.peek(@sign_in_ip_bucket, range, ip_window()), else: 0

    # Past `ip_closed_after` an outage refuses the attempt anyway, so there is
    # nothing for a probe to decide.
    probe = if ip_failures < Challenge.threshold(:ip_closed_after), do: config
    outage_before? = Challenge.outage?()

    config
    |> Challenge.verify(token, :sign_in, verify_opts(ip))
    |> overloaded_during_outage(outage_before?)
    |> overloaded_crowd_only(crowd_only?)
    |> outage_aware(probe)
    |> sign_in_verdict(ip_failures)
    |> decided(:sign_in)
  end

  defp spend_free_ip(range) do
    case ThrottleStore.hit(@free_ip_bucket, range, ip_window(), Challenge.threshold(:ip)) do
      {:allow, _count} -> :free
      {:deny, _retry_after} -> :spent
    end
  end

  # A check this node could not run, while an outage window was already open:
  # the same bounded treatment as an attempt with no token. `outage_before?`
  # is read before the check, so nothing that happens during it, whether
  # caused by this attempt or another, can open the window for this attempt.
  # With no window open the result stays as it is, and is refused.
  defp overloaded_during_outage({:error, {:overloaded, _reason}}, true),
    do: {:error, {:unavailable, :outage}}

  defp overloaded_during_outage(result, _outage_before?), do: result

  # A check this node could not run, for an attempt asked for one only because
  # of crowd pressure: the same bounded treatment as an outage. Neither of this
  # account's nor this address's own allowances is spent, so admitting it
  # within `ip_closed_after` and the account's budget gives up nothing those
  # two allowances held before crowd pressure existed. An attempt either
  # allowance asked for is still refused.
  defp overloaded_crowd_only({:error, {:overloaded, _reason}}, true),
    do: {:error, {:unavailable, :overloaded}}

  defp overloaded_crowd_only(result, _crowd_only?), do: result

  # A missing token while this node has just seen the provider fail is the
  # provider being down — the widget could not load — and gets the same
  # bounded treatment as a token the provider could not check. When nothing
  # has armed the window, `config` (nil for no probe) may ask the provider
  # whether it is up (`Challenge.probe_outage/1`). Only here, so only for a
  # required sign-in or registration; never for a form.
  defp outage_aware({:error, :missing} = missing, config) do
    if Challenge.outage?() or probe(config) == :armed,
      do: {:error, {:unavailable, :outage}},
      else: missing
  end

  defp outage_aware(result, _config), do: result

  defp probe(nil), do: :skipped
  defp probe(config), do: Challenge.probe_outage(config)

  @doc """
  Whether a sign-in from this context would be asked for a challenge before
  any address is typed — for the sign-in page to show the widget on its first
  render (`KilnCMSWeb.SignInLive`): the client address's allowance is spent,
  or there is crowd pressure and the browser carries no known-device entry
  for this site. Whose entry it is plays no part: no address is known yet.
  Charges nothing.
  """
  @spec sign_in_preshow?(map()) :: boolean()
  def sign_in_preshow?(context) do
    config = Challenge.config()

    applies?(config, context) and
      (address_spent?(context) or
         (pressure_axis(config, context) != nil and not known_device_entries?(context)))
  end

  defp address_spent?(context) do
    case client_range(client_ip(context)) do
      range when is_binary(range) ->
        ThrottleStore.peek(@free_ip_bucket, range, ip_window()) >= Challenge.threshold(:ip)

      nil ->
        false
    end
  end

  @doc """
  Counts one failed sign-in against the caller's client address. Called for a
  credential failure only (a wrong password or an unknown address), never for a
  challenge refusal or a throttle, and only while sign-in is `:adaptive`. It
  decides where a provider outage stops admitting unverified attempts.

  Never inside a transaction (`ThrottleStore.hit/5` raises there).
  """
  @spec record_sign_in_failure(map()) :: :ok
  def record_sign_in_failure(context) do
    with %Challenge.Config{sign_in: :adaptive} <- Challenge.config(),
         range when is_binary(range) <- client_range(client_ip(context)) do
      ThrottleStore.hit(@sign_in_ip_bucket, range, ip_window(), @count_only)
    end

    :ok
  end

  @doc """
  Hands back the client address's free attempt when the password turned out
  right, so the people behind one address are not challenged for their own
  successful sign-ins — only failures keep it spent.

  Only when `context` says this attempt reserved one (`sign_in_reserving/3`),
  and only while the address has failed fewer than `ip_threshold` times in
  the window. The unit goes back to the current window.
  """
  @spec record_sign_in_success(map()) :: :ok
  def record_sign_in_success(context) do
    with true <- reserved?(context),
         %Challenge.Config{sign_in: :adaptive} <- Challenge.config(),
         range when is_binary(range) <- client_range(client_ip(context)),
         true <-
           ThrottleStore.peek(@sign_in_ip_bucket, range, ip_window()) <
             Challenge.threshold(:ip) do
      ThrottleStore.refund(@free_ip_bucket, range, ip_window())
    end

    :ok
  end

  @doc """
  Clears the API sign-in's count of attempts on `identifier` from the client
  range in `context` (`AccountThrottle.forgive_api_attempts/2`), at the same
  moments `AccountThrottle.forgive/1` clears the account-wide one: a sign-in
  that completed, from that range.
  """
  @spec forgive_sign_in(map(), String.t()) :: :ok
  def forgive_sign_in(context, identifier) when is_binary(identifier) do
    case client_range(client_ip(context)) do
      range when is_binary(range) -> AccountThrottle.forgive_api_attempts(identifier, range)
      nil -> :ok
    end
  end

  defp reserved?(context) when is_map(context), do: Map.get(context, @reserved_key) == true
  defp reserved?(_context), do: false

  @doc false
  # The key the address axis counts `ip` under, for tests that read its
  # buckets directly.
  @spec address_key(String.t()) :: String.t()
  def address_key(ip) when is_binary(ip), do: client_range(ip)

  @doc """
  The verdict for a registration carrying `token`. Under `:adaptive` every
  registration from an address spends one of its free ones atomically, so a
  burst cannot all skip the challenge.
  """
  @spec registration(map(), term()) :: verdict()
  def registration(context, token) do
    config = Challenge.config()

    case config.registration do
      :off ->
        :ok

      mode ->
        ip = client_ip(context)

        if mode == :always or spend_free_registration(ip) == :spent,
          do: verify_registration(config, ip, token),
          else: decided(:ok, :register, :not_required)
    end
  end

  defp verify_registration(config, ip, token) do
    outage_before? = Challenge.outage?()

    config
    |> Challenge.verify(token, :register, verify_opts(ip))
    |> overloaded_during_outage(outage_before?)
    |> outage_aware(config)
    |> registration_verdict()
    |> decided(:register)
  end

  defp spend_free_registration(nil), do: :free

  defp spend_free_registration(ip) do
    window = Challenge.threshold(:registration_window)

    case ThrottleStore.hit(@register_ip_bucket, ip, window, Challenge.threshold(:registration)) do
      {:allow, _count} -> :free
      {:deny, _retry_after} -> :spent
    end
  end

  @doc """
  Whether a registration from this context would be asked for a challenge
  before its first submit. Charges nothing.
  """
  @spec registration_preshow?(map()) :: boolean()
  def registration_preshow?(context) do
    case Challenge.config().registration do
      :always -> true
      :adaptive -> registrations(client_ip(context)) >= Challenge.threshold(:registration)
      :off -> false
    end
  end

  defp registrations(nil), do: 0

  defp registrations(ip),
    do: ThrottleStore.peek(@register_ip_bucket, ip, Challenge.threshold(:registration_window))

  # Off, or the headless door while the operator has not opted it in.
  defp applies?(%Challenge.Config{sign_in: :off}, _context), do: false

  defp applies?(%Challenge.Config{api_sign_in: api?}, context) do
    surface(context) != :api or api?
  end

  defp sign_in_verdict(:ok, _ip_failures), do: {:ok, :passed}
  defp sign_in_verdict({:error, :missing}, _ip_failures), do: {{:refuse, :required}, :missing}

  defp sign_in_verdict({:error, {:unavailable, reason}}, ip_failures) do
    if ip_failures >= Challenge.threshold(:ip_closed_after) do
      fail_closed_logged(reason)
      {{:refuse, :unavailable}, :fail_closed}
    else
      {:ok, :fail_open}
    end
  end

  defp sign_in_verdict({:error, {:overloaded, _reason}}, _ip_failures),
    do: {{:refuse, :unavailable}, :overloaded}

  defp sign_in_verdict({:error, _refusal}, _ip_failures), do: {{:refuse, :failed}, :failed}

  defp registration_verdict(:ok), do: {:ok, :passed}
  defp registration_verdict({:error, :missing}), do: {{:refuse, :required}, :missing}
  defp registration_verdict({:error, {:unavailable, _reason}}), do: {:ok, :fail_open}

  defp registration_verdict({:error, {:overloaded, _reason}}),
    do: {{:refuse, :unavailable}, :overloaded}

  defp registration_verdict({:error, _refusal}), do: {{:refuse, :failed}, :failed}

  defp decided({verdict, decision}, action), do: decided(verdict, action, decision)

  defp decided(verdict, action, decision) do
    :telemetry.execute([:kiln_cms, :challenge, :decision], %{count: 1}, %{
      action: action,
      decision: decision
    })

    verdict
  end

  # Logged because it refuses people who might be legitimate: an outage at the
  # provider, from an address that has already failed many sign-ins. Once a
  # minute per node, so an outage is not also a log flood.
  defp fail_closed_logged(reason) do
    allowed =
      try do
        match?(
          {:allow, _},
          ThrottleStore.Local.hit(:challenge_fail_closed_logged, :timer.minutes(1), 1)
        )
      rescue
        ArgumentError -> true
      end

    if allowed do
      Logger.error(
        "Human verification is unavailable (#{reason}); refusing password sign-ins from " <>
          "client addresses past the failure threshold until the provider answers."
      )
    end
  end

  defp verify_opts(ip), do: [hostname?: hostname_check(), remote_ip: ip]

  # Only hosts this deployment serves, or the operator's own list — never the
  # host the request named, which the caller chooses (a POST's `Host` header,
  # a LiveView join URL). See `KilnCMS.Challenge.hostname_allowed?/1`.
  defp hostname_check do
    if verify_hostname?(), do: &Challenge.hostname_allowed?/1
  end

  # A form's, which may carry its site's own keys.
  defp hostname_check(config) do
    if verify_hostname?(), do: &Challenge.hostname_allowed?(&1, config)
  end

  defp verify_hostname?,
    do: Keyword.get(Application.get_env(:kiln_cms, Challenge, []), :verify_hostname, true)

  defp surface(context), do: context |> challenge_context() |> Map.get(:surface, :browser)

  defp browser?(context), do: match?(%{surface: :browser}, challenge_context(context))

  defp challenge_context(context) when is_map(context) do
    case Map.get(context, Challenge.context_key()) do
      %{} = challenge -> challenge
      _none -> %{}
    end
  end

  defp challenge_context(_context), do: %{}

  # The client address every door records for the audit log: the conn's
  # (behind trusted proxies, `Plugs.ClientIp`) or the socket handshake's.
  defp client_ip(context) when is_map(context) do
    case get_in(context, [Recorder.context_key(), :ip]) do
      ip when is_binary(ip) and ip != "" -> ip
      _none -> nil
    end
  end

  defp client_ip(_context), do: nil

  # The client the address axis counts: the address, or its IPv6 `/64`. Text
  # that does not parse as an address keeps its own key rather than none.
  defp client_range(nil), do: nil
  defp client_range(ip), do: Cidr.client_range(ip) || ip

  defp ip_window, do: Challenge.threshold(:ip_window)
end
