defmodule KilnCMS.Challenge do
  @moduledoc """
  Adaptive human verification for password sign-in and registration, and
  opt-in verification on public forms (#2249).

  A challenge is asked for only when an attempt looks like part of a guessing
  run, so most people never see one. The provider is the operator's pick
  among the registered ones (`KilnCMS.Challenge.Registry`): Cloudflare
  Turnstile (`KilnCMS.Challenge.Providers.Turnstile`, recommended), Google
  reCAPTCHA v2 (`KilnCMS.Challenge.Providers.Recaptcha`), or one a plugin
  contributes (`Kiln.Challenge.Provider`). `KilnCMS.Challenge.Gate` makes that decision on the
  actions themselves; this module is the operator's configuration and the one
  place a token is verified.

  ## Sign-in and registration are the operator's, deployment-wide

  Everything about them is the operator's: the provider, its keys, and the
  modes. They have no per-site setting, and that is a security property rather
  than a missing feature. An account is global — one `User` signs in on every site it
  belongs to — so a site that could turn sign-in challenges off would be the
  door every *other* site's users are guessed through. Whether a challenge is
  needed is decided from the account's and the caller's own counters, never
  from the host that was dialled.

      config :kiln_cms, KilnCMS.Challenge,
        provider: "turnstile",            # CHALLENGE_PROVIDER: turnstile,
                                          # recaptcha or a plugin's id
        site_key: "0x4AAAA…",             # CHALLENGE_SITE_KEY
        secret_key: {:env, %{"var" => "CHALLENGE_SECRET_KEY"}},
                                          # or CHALLENGE_SECRET_KEY_FILE
        sign_in: :adaptive,               # :off | :adaptive
        registration: :adaptive,          # :off | :adaptive | :always
        api_sign_in: false,               # CHALLENGE_API_SIGN_IN: challenge
                                          # POST /api/auth/sign_in too. Left
                                          # unset, it is false today and will
                                          # change to true with a provider in
                                          # a later release (see
                                          # `api_sign_in_setting/0`)
        forms: true,                      # CHALLENGE_FORMS: let a form ask for
                                          # one (`KilnCMS.CMS.Form.challenge`)
        hostnames: [],                    # CHALLENGE_HOSTNAMES: extra hosts a
                                          # token may be solved on
        disabled: false                   # KILN_CHALLENGE_DISABLED

  The secret is read through `KilnCMS.Keys` (`fetch(:challenge_secret)`) only
  when a token is verified, never cached and never logged. Whether the feature
  is on depends on its *source* being configured, so a secret file that cannot
  be read makes verification unavailable (bounded fail-open) rather than
  switching challenges off. The exception is a node with nothing left to read
  it with (see "When this node cannot run the check").

  ## Public forms

  Forms are the one place a *site* chooses: each `KilnCMS.CMS.Form` carries
  `challenge: :off | :always` (`:off` by default), because a form that turns
  it off exposes only that site's own inbox. The operator still holds the
  ceiling — `forms: false` (`CHALLENGE_FORMS=false`), the kill switch or an
  unusable provider makes every form `:off` in effect (`form_required?/2`),
  and an admin cannot switch a form to `:always` while that is so
  (`KilnCMS.CMS.Validations.ChallengeAvailable`). What a form submission's
  answer does is `KilnCMS.Challenge.Gate.form/3`'s to decide.

  A site may also bring its own provider and keys for its forms, or turn them
  off for all of them (#2505, `KilnCMS.CMS.SiteChallengeSettings`). So nothing
  about a form reads `config/0`: `KilnCMS.Challenge.SiteSettings` answers the
  `Config` in force for the form's site, whose `source` says whose keys it
  carries, and the functions here take that. A site's keys are kept out of
  everything node-wide on this page: the outage window, the probe, and the
  counter that notices a wrong reCAPTCHA secret.

  ## When nothing is required

  With no provider, an id no installed provider answers to, a provider that
  fails `Kiln.Challenge.Provider.conformance/1`, a missing site key or
  secret, or the kill switch on, **nothing is required anywhere**: no widget
  is drawn, the Content-Security-Policy is not widened, and every attempt is
  decided exactly as it was before this existed. A provider that is named but
  unusable is logged at most once a minute per node (and an unknown or
  non-conforming one at boot), so a typo is visible rather than silently
  turning the control off.

  ## Resolved once

  A provider in use is resolved and checked once per node and value
  (`:persistent_term`), into a `Descriptor`. Request paths read only that:
  they never call a provider's callbacks, so a plugin's provider cannot slow
  or crash a page by what its `widget/0` does. Only `verify/2` runs per
  attempt, in a task under the deadline.

  ## What the core checks, whatever the provider

  A provider's pass reports where the token was solved
  (`t:Kiln.Challenge.Provider.claims/0`), and `verify/4` enforces it: a
  hostname that is missing or not this deployment's (`hostname_allowed?/1`)
  is `:hostname_mismatch`, and an action that differs from the one the
  widget was drawn for is `:action_mismatch`. A provider answering outside
  its contract is read conservatively: a refusal Kiln does not know
  (`:missing` and `:malformed` included, which only the core's own precheck
  may give) is `:invalid`, never "no token".

  ## Cloudflare's test keys, on a development machine

  `config :kiln_cms, KilnCMS.Challenge, test_keys: true` (set in
  `config/dev.exs` only) lets Turnstile's published test keys work locally.
  A pass with a test secret is reported solved on `example.com` with no
  action, which the checks above refuse. With the flag, and only when the
  build is `:dev` or `:test`, the provider is the built-in Turnstile, and
  both the site key and the secret are Cloudflare's test keys, the hostname
  must be `example.com` instead of this deployment's and an answer without an
  action is accepted; one naming another action is still refused. A release
  ignores the flag, and says so at boot (`test_keys_boot_warning/0`).

  ## When this node cannot run the check

  A check that could not run on this node does not show that the provider is
  failing, so it has a result of its own, `{:error, {:overloaded, reason}}`,
  outside `:unavailable`:

    * `:busy` — the check's task could not start under
      `KilnCMS.TaskSupervisor` (no room, or not running), or ended the way a
      task stopped with it does (see below). Also when a built-in provider's
      check, or a probe, was stopped at its deadline before it started to look
      up the provider's host, the first thing it does: the provider was never
      asked;
    * `:too_many_outbound_requests` — the check waited for one of the node's
      outbound slots (`KilnCMS.SafeFetch`) and did not finish for want of it:
      it never got one, or it was stopped at its deadline, or crashed, having
      waited;
    * `:lookup_unavailable` — the check had no address to send a request to: a
      lookup failed or did not finish, or what it gave is refused
      (`KilnCMS.Webhooks.SafeUrl`), as is a URL Kiln may not request. Also when
      its lookups worked but took too long, and it was then stopped at its
      deadline, or crashed. A lookup can't tell a problem with this node's DNS
      from one with the provider's, so it is never read as the provider
      failing;
    * `:no_socket` — a request of the check's failed because this node had no
      file descriptor, port, address or memory left for it
      (`t:KilnCMS.SafeFetch.pool_event/0`), whatever the check made of that.
      Also when there was no file descriptor or memory left to read a secret
      kept in a file, and so the check never started.

  When more than one applies, a wait for a slot is the one reported, then
  `:busy`, then a lookup, then `:no_socket`.

  It never opens the outage window (`outage?/0`) or extends it, and is never
  an answer from the provider. What it does to an attempt is
  `KilnCMS.Challenge.Gate`'s to decide. A pass or a refusal stands even when
  the check had to wait, a lookup failed, or a request had no socket. So does
  a provider failure once every request has its address and its slot and none
  failed as `:no_socket`: an error answer, a refused connection, or a request
  timing out on its own, even after a slow lookup.

  A provider cannot return this result: one that returns it, or any of its
  reasons, is read as any other answer outside its contract. How its check
  ends can still lead to it. Unless the check waited for a slot, which is
  reported first, one whose process exits as `:shutdown`, `{:shutdown, _}`,
  `:killed` or `:noproc` is `:busy`, whatever stopped it. A plugin's provider
  can exit like that too, for example along with a process it is linked to, so
  a real outage there can be refused instead of opening the window.

  The result covers those cases and no others, so a fault on this node can
  still count as the provider failing. A connection to an IPv6 address, or one made with
  OTP's `socket` backend, may look its address up again, and that lookup isn't
  counted. A token's check that crashes, with none of the above, still counts
  as unavailable (`:crashed`), and so does a crash in checking the hostname
  after a pass. So does a secret that cannot be read (`:not_configured`),
  except as above: a missing file, say, or one Kiln may not read.

  A network this node can't reach (`:enetunreach` or `:ehostunreach`), or a
  connection it isn't allowed to make (`:eacces` or `:eperm`), still counts as
  the provider failing. With an IPv6 address, a node that has no usable IPv6
  network can fail with `:eaddrnotavail` instead, which is `:no_socket`.

  A check stopped at its deadline can have spent its time on this node alone,
  after a quick lookup and before it waited for a slot or sent its request. It
  still counts as unavailable (`:timeout`). A plugin's provider may also do
  something else before its first request, or make none, so a check by one
  that was stopped before it looked up a host counts as that too.

  A check that can't load this server's CA certificates crashes. They are
  loaded at boot when a provider is configured, and kept, so a check loads
  them only if that load failed, found none, or hadn't finished. The reason
  OTP gives for a failed load doesn't settle why it failed. Having no
  descriptor left can look the same as a CA bundle that is unreadable or
  invalid or, with `public_key`'s `cacerts_path` set, missing. So it is never
  `:no_socket`.

  A check waits for a slot for at most a third of its deadline and never over
  half a second, counted from when the check starts and shared by every
  request it makes, so one that gets its slot still has time to use it. Its
  lookups took too long when the ones that worked took more than that in
  total. The reason is logged at most once a minute per node.

  ## Thresholds

  Operator config only, with these defaults:

    * `account_threshold: 3` — sign-in attempts on one submitted address in
      the account budget's window (`KilnCMS.Accounts.AccountThrottle`, 15 min);
    * `api_account_ceiling: 10` — sign-in attempts on one submitted address,
      from every door and client range together, past which the API sign-in
      asks for a challenge however few came from its own range. Always held
      below the account's budget (`KilnCMS.Accounts.AccountThrottle`, 20), so
      rotating client ranges cannot spend that budget, and pause the
      account, without meeting a challenge;
    * `ip_threshold: 5` — failed sign-ins from one client address in
      `ip_window` (15 min);
    * `ip_closed_after` — failed sign-ins from one address past which a provider
      outage stops admitting unverified attempts; `ip_threshold * 4` (20) by
      default;
    * `registration_threshold: 2` — registrations from one address in
      `registration_window` (1 h);
    * `deadline: 3_000` — the whole verification, DNS included, in ms;
    * `outage_window: 60_000` — how long an "unavailable" answer makes a
      missing token count as the provider being down (`outage?/0`);
    * `outage_probe: true` — whether a required sign-in or registration with
      no token may ask the provider whether it is up (`probe_outage/1`);
      `false` turns the probe off;
    * `outage_probe_interval: 30_000` — at most one probe per node in this
      many ms; never less than twice `deadline`.

  ## When the widget cannot load

  A total outage at the provider usually takes the widget's script with it,
  so nobody submits a token, nothing reaches the provider, and `outage?/0`
  would never turn on: every attempt that needed a challenge would be refused
  for want of one. `probe_outage/1` closes that gap. A required sign-in or
  registration with no token, while nothing has armed the window, may ask the
  provider about a token that cannot be genuine (`"kiln-outage-probe"`, with
  the secret and nothing else). An answer that it is unavailable arms the
  window and that attempt is decided as during any outage; any real answer
  leaves everything as it was.

  The probe adds no way past the check: it arms only when a junk-token attempt
  would itself be admitted fail-open at that moment, because it is that
  request, sent by Kiln and run the same way. What makes the provider look
  unavailable to a probe makes it look so to a token. A probe this node could
  not run (see "When this node cannot run the check") never arms it, and the
  attempt is refused for want of a token. The deadline bounds the network
  call alone: the secret is read before it, as for a token, so a slow key
  store delays the attempt but never arms the window as a timeout. A secret
  that cannot be read arms it as `:not_configured`, as it does for a token,
  unless that is for want of a descriptor or memory on this node
  (`:no_socket`). A crash in Kiln's own task (`:crashed`) never arms it.

  Bounded on purpose: only the built-in Turnstile and reCAPTCHA (a plugin's
  provider is never called for it); never for a public form, which holds a
  tokenless submission whatever the provider says; at most one probe per node
  per `outage_probe_interval`, with every other request in the meantime
  answered at once rather than waiting; and not at all while the provider gave
  a real answer to a sign-in or registration within the interval (an answer
  to a public form, which anyone can post, does not count), or for a client
  address past `ip_closed_after`, which an outage would refuse anyway.
  """

  require Logger

  alias KilnCMS.Challenge.OutageProbe
  alias KilnCMS.Challenge.Providers.Recaptcha
  alias KilnCMS.Challenge.Providers.Turnstile
  alias KilnCMS.Challenge.Registry
  alias KilnCMS.Challenge.SiteSettings
  alias KilnCMS.Challenge.Siteverify
  alias KilnCMS.Challenge.Transport

  @context_key :kiln_challenge
  @outage_key {__MODULE__, :outage_until}
  @descriptor_key {__MODULE__, :descriptor}
  @test_keys_logged_key {__MODULE__, :test_keys_logged}
  @test_keys_hostname "example.com"

  @provider_id ~r/\A[a-z][a-z0-9_]{0,31}\z/

  @refusals [:invalid, :expired, :hostname_mismatch, :action_mismatch]
  @unavailable [
    :timeout,
    :transport,
    :http_status,
    :malformed_response,
    :not_configured,
    :crashed
  ]

  # `t:site_fault/0`.
  @site_faults [:secret_unreadable, :settings_unreadable, :settings_changed]

  # What a probe answering this arms the outage window on. Never `:crashed`,
  # which is this node's own task failing and says nothing about the provider.
  # A probe this node could not run is not `:unavailable` at all.
  @probe_arms [:timeout, :transport, :http_status, :malformed_response, :not_configured]

  # Why a secret file could not be read, when this node had no descriptor or
  # memory left to read it with. Any other reason is about the file.
  @nothing_left [:emfile, :enfile, :enomem]

  # How a task ends when it was stopped, rather than failing by itself.
  @stopped [:shutdown, :killed, :noproc]

  # The most of a check's deadline that may go on waiting for an outbound slot,
  # and on lookups that work before they count as slow.
  @max_slot_wait 500

  # A check's counts (`:atomics`): the requests that found every outbound slot
  # taken, and those of them that then got one; the lookups started, those
  # that gave an address to connect to, and the time those took, in ms; and the
  # requests this node had no socket for.
  @waiting 1
  @acquired 2
  @resolving 3
  @resolved 4
  @resolved_ms 5
  @no_socket 6

  # How long boot waits for the CA certificates, in ms. They take a few to load.
  @ca_certificates_limit 2_000

  @token_max_bytes 2048

  @default_deadline 3_000

  @type mode :: :off | :adaptive | :always
  @type surface :: :browser | :api
  @type action :: :sign_in | :register | :form

  defmodule Descriptor do
    @moduledoc """
    A provider as the core uses it: `Kiln.Challenge.Provider.describe/1`'s
    answer, checked once and memoised (see `KilnCMS.Challenge`). `fingerprint`
    is a short digest of what the browser is told (the widget data), part of a
    delivered page's ETag. `blocker_hosts` are the hosts the widget loads from
    (its `script_src` and `frame_src` origins, downcased, once each), which the
    page names for a visitor whose content blocker stopped the script.
    """
    @enforce_keys [
      :id,
      :label,
      :module,
      :script_url,
      :global,
      :api,
      :render_options,
      :action_option,
      :onload_param,
      :response_field,
      :interactive,
      :csp,
      :blocker_hosts,
      :fingerprint
    ]
    defstruct @enforce_keys

    @type t :: %__MODULE__{
            id: String.t(),
            label: String.t(),
            module: module(),
            script_url: String.t(),
            global: String.t(),
            api: :explicit_render,
            render_options: map(),
            action_option: String.t() | nil,
            onload_param: String.t() | nil,
            response_field: String.t() | nil,
            interactive: boolean(),
            csp: Kiln.Challenge.Provider.csp_sources(),
            blocker_hosts: [String.t()],
            fingerprint: String.t()
          }
  end

  defmodule Config do
    @moduledoc """
    The resolved configuration: `provider` (the module) and `descriptor` are
    `nil` whenever nothing may be required (see `KilnCMS.Challenge`), and both
    modes are then `:off`.

    `source` is whose keys these are: the operator's, or one site's own for its
    public forms (`KilnCMS.Challenge.SiteSettings`). `held` is set when a site's
    own settings exist but cannot be used: nothing can be drawn or verified, and
    a form that asks for a check still needs one, so what it is sent is held.
    """
    @enforce_keys [
      :provider,
      :descriptor,
      :site_key,
      :sign_in,
      :registration,
      :api_sign_in,
      :forms
    ]
    defstruct @enforce_keys ++ [source: :operator, held: nil]

    @type source :: :operator | {:site, Ash.UUID.t()}
    @type held :: :settings_unreadable | :provider_gone

    @type t :: %__MODULE__{
            provider: module() | nil,
            descriptor: KilnCMS.Challenge.Descriptor.t() | nil,
            site_key: String.t() | nil,
            sign_in: :off | :adaptive,
            registration: :off | :adaptive | :always,
            api_sign_in: boolean(),
            forms: boolean(),
            source: source(),
            held: held() | nil
          }
  end

  @doc """
  The configuration in effect now. Cheap enough to call per request: it reads
  application env, the memoised provider descriptor, and checks that a secret
  *source* is configured (a set variable or a file path) without reading the
  secret.
  """
  @spec config() :: Config.t()
  def config do
    opts = settings()

    case usable_provider(opts) do
      {:ok, descriptor, site_key} ->
        %Config{
          provider: descriptor.module,
          descriptor: descriptor,
          site_key: site_key,
          sign_in: mode(opts[:sign_in], [:off, :adaptive], :adaptive),
          registration: mode(opts[:registration], [:off, :adaptive, :always], :adaptive),
          api_sign_in: opts[:api_sign_in] == true,
          forms: opts[:forms] != false
        }

      :off ->
        off()
    end
  end

  @doc """
  Whether the operator lets public forms ask for a challenge at all: the kill
  switch is off and `forms` is not `false` (`CHALLENGE_FORMS`). The ceiling a
  site's own keys are held to (`KilnCMS.Challenge.SiteSettings`), which unlike
  `forms_available?/1` does not depend on the operator having a provider.
  """
  @spec forms_allowed?() :: boolean()
  def forms_allowed? do
    opts = settings()
    opts[:disabled] != true and opts[:forms] != false
  end

  @doc """
  The providers a site may pick for its own keys, as `{id, label}`: the
  built-in ones, and the plugin's the operator named (`CHALLENGE_PROVIDER`),
  whether or not the operator's own keys are set. A plugin's provider is the
  operator's to vet, because its script runs on the site's pages.
  """
  @spec site_providers() :: [{String.t(), String.t()}]
  def site_providers do
    named = settings()[:provider]
    built_in = Enum.map(Registry.built_in(), & &1.id())
    ids = if is_binary(named) and named != "", do: built_in ++ [named], else: built_in

    for id <- Enum.uniq(ids), {:ok, descriptor} <- [descriptor(id)] do
      {descriptor.id, descriptor.label}
    end
  end

  @doc """
  The `Config` for a site's own keys on its public forms, or `:provider_gone`
  when `provider_id` is no longer one a site may pick (`site_providers/0`).
  Sign-in and registration are `:off` in it: they are never a site's.
  """
  @spec site_config(Ash.UUID.t(), String.t(), String.t()) :: {:ok, Config.t()} | :provider_gone
  def site_config(org_id, provider_id, site_key) do
    with true <- List.keymember?(site_providers(), provider_id, 0),
         {:ok, descriptor} <- descriptor(provider_id) do
      {:ok,
       %{
         off()
         | provider: descriptor.module,
           descriptor: descriptor,
           site_key: site_key,
           forms: true,
           source: {:site, org_id}
       }}
    else
      _not_usable -> :provider_gone
    end
  end

  @doc "The `Config` of a site whose own settings exist but cannot be used."
  @spec held_config(Ash.UUID.t(), Config.held()) :: Config.t()
  def held_config(org_id, reason), do: %{off() | source: {:site, org_id}, held: reason}

  @doc "The `Config` of a site that turned the check off for its forms."
  @spec site_off_config(Ash.UUID.t()) :: Config.t()
  def site_off_config(org_id), do: %{off() | source: {:site, org_id}}

  @doc "Whether any surface can ask for a challenge right now."
  @spec enabled?(Config.t()) :: boolean()
  def enabled?(%Config{provider: nil}), do: false
  def enabled?(%Config{sign_in: :off, registration: :off}), do: false
  def enabled?(%Config{}), do: true

  @doc """
  What the browser needs to draw the widget for `action`, or `nil` when no
  challenge can be asked for there.
  """
  @spec widget(Config.t(), action()) :: map() | nil
  def widget(%Config{provider: nil}, _action), do: nil

  def widget(%Config{} = config, :form) do
    if forms_available?(config), do: widget_map(config, :form)
  end

  def widget(%Config{} = config, action) when action in [:sign_in, :register] do
    if mode_for(config, action) != :off, do: widget_map(config, action)
  end

  # `action` is what the widget is drawn for and what verification expects;
  # `action_option` is the render option the provider takes it under (`nil`
  # when its widget has none, as reCAPTCHA v2's has not).
  defp widget_map(%Config{descriptor: descriptor} = config, action) do
    %{
      provider: descriptor.id,
      script_url: descriptor.script_url,
      global: descriptor.global,
      site_key: config.site_key,
      action: action_name(action),
      api: descriptor.api,
      render_options: descriptor.render_options,
      action_option: descriptor.action_option,
      onload_param: descriptor.onload_param,
      response_field: descriptor.response_field,
      interactive: descriptor.interactive,
      blocker_hosts: descriptor.blocker_hosts
    }
  end

  @doc """
  `widget/2`'s answer as a headless client is told it — the form schema's
  `challenge` object and a refused API sign-in's `meta`: what to load
  (`script_url`, `global`, and `onload_param` when the script reports
  readiness through a named callback), what to pass `render`
  (`render_options`, `site_key`, and the `action` under `action_option` when
  that is not `null`), whether people have to interact (`interactive`) and
  which browser API that is (`api`, today always `"explicit_render"`).
  """
  @spec headless_widget(map()) :: map()
  def headless_widget(widget) do
    # `blocker_hosts` stays out: it is a sentence for people on Kiln's own
    # page, not part of the form schema or the API's contract.
    widget
    |> Map.take([
      :provider,
      :site_key,
      :script_url,
      :action,
      :global,
      :onload_param,
      :render_options,
      :action_option,
      :interactive
    ])
    |> Map.put(:api, to_string(widget.api))
  end

  @doc """
  Whether a form's widget can be drawn at all: a usable provider, and the
  operator has not turned forms off (`forms: false`, `CHALLENGE_FORMS`). The
  kill switch and an unusable provider both leave `provider` `nil`. `false`
  too when a site's own settings cannot be used (`held`), where
  `form_required?/2` is still `true`.
  """
  @spec forms_available?(Config.t()) :: boolean()
  def forms_available?(%Config{provider: nil}), do: false
  def forms_available?(%Config{forms: forms}), do: forms == true

  @doc """
  Whether `form`'s submissions need a challenge right now: the form asks for
  one (`challenge: :always`) and `forms_available?/1`. The form's own setting
  is clamped here on every read, so turning the operator's switch off takes
  effect everywhere at once without touching a single row.

  Also when the site's own settings are set but cannot be used (`held`): there
  is no widget to complete, and everything the form is sent is held. A fault in
  the settings must not quietly take the check off.
  """
  @spec form_required?(Config.t(), map() | nil) :: boolean()
  def form_required?(%Config{held: held}, %{challenge: :always}) when held != nil, do: true
  def form_required?(%Config{} = config, %{challenge: :always}), do: forms_available?(config)
  def form_required?(%Config{}, _form), do: false

  @doc """
  What a page that draws a form's widget depends on beyond the form itself:
  the provider, the site key and a digest of the widget data the page is
  rendered with, as `"provider:site_key:digest"` — or `""` when no form can
  ask for a challenge, or `"held"` when the site's own settings cannot be used,
  so a page without the widget is never taken for one with it. Part of a delivered page's ETag, so changing any of
  them (a plugin update that changes its script, say) moves it.
  """
  @spec forms_fingerprint(Config.t()) :: String.t()
  def forms_fingerprint(%Config{held: held}) when held != nil, do: "held"

  def forms_fingerprint(%Config{} = config) do
    if forms_available?(config),
      do: "#{provider_id(config)}:#{config.site_key}:#{config.descriptor.fingerprint}",
      else: ""
  end

  @doc "The mode `action` runs under."
  @spec mode_for(Config.t(), action()) :: mode()
  def mode_for(%Config{sign_in: mode}, :sign_in), do: mode
  def mode_for(%Config{registration: mode}, :register), do: mode

  @doc """
  The origins the auth pages' policy must add while a challenge can be shown
  there — empty lists otherwise (`KilnCMSWeb.Plugs.ChallengeCsp`).
  """
  @spec csp_sources(Config.t()) :: Kiln.Challenge.Provider.csp_sources()
  def csp_sources(%Config{} = config) do
    if enabled?(config),
      do: config.descriptor.csp,
      else: no_sources()
  end

  @doc """
  The origins a page drawing a form's widget must add — empty lists unless
  `forms_available?/1`. Only for a response that actually renders a form that
  needs one (`KilnCMSWeb.Plugs.ChallengeCsp.widen_for_forms/2`,
  `KilnCMSWeb.Embed.content_security_policy/2`).
  """
  @spec csp_sources(Config.t(), :forms) :: Kiln.Challenge.Provider.csp_sources()
  def csp_sources(%Config{} = config, :forms) do
    if forms_available?(config),
      do: config.descriptor.csp,
      else: no_sources()
  end

  defp no_sources, do: %{script_src: [], frame_src: [], connect_src: []}

  @doc """
  The Ash context naming where an attempt came from, merged into a sign-in's or
  a registration's `context:` by each door (`KilnCMSWeb.Plugs.SecurityContext`,
  `KilnCMSWeb.SignInLive`, `KilnCMSWeb.ApiAuthController`).

  `surface` decides whether the `api_sign_in` switch applies. `extra` carries
  the sign-in page's own presentation hints (`:preshow_sign_in`,
  `:preshow_register`, `:fallback`), which the action ignores, and on the
  browser doors `:known_device_cookie`: the raw, still-encrypted value of the
  cookie a browser that signed in to an account before carries
  (`KilnCMSWeb.KnownDeviceCookie`, checked by `KilnCMS.Accounts.KnownDevice`),
  absent when there is none. The site it may vouch for is the context's org
  (`KilnCMS.Security.Recorder.tenant_key/0`), never a host. Deliberately no
  request host: the host a request names is the caller's to choose, so it must
  not decide which hostname a token may have been solved on (see
  `hostname_allowed?/1`).
  """
  @spec context(surface(), map()) :: map()
  def context(surface, extra \\ %{}) when surface in [:browser, :api] do
    %{@context_key => Map.put(extra, :surface, surface)}
  end

  @doc "The key `context/2` writes under."
  @spec context_key() :: atom()
  def context_key, do: @context_key

  @doc """
  Whether a token solved on `hostname` may be used here: a host this
  deployment serves (`KilnCMSWeb.Tenant.deployment_host?/1` — every site, its
  console host, the canonical base host) or one the operator listed in
  `hostnames:` (`CHALLENGE_HOSTNAMES`). An account is global, so the site a
  person solved the check on says nothing about which site's sign-in they use
  it for; a host the deployment does not serve is someone else's page.
  """
  @spec hostname_allowed?(String.t()) :: boolean()
  def hostname_allowed?(hostname) when is_binary(hostname),
    do: listed_hostname?(hostname) or KilnCMSWeb.Tenant.deployment_host?(hostname)

  def hostname_allowed?(_hostname), do: false

  @doc """
  `hostname_allowed?/1` for the keys `config` carries. A site's own keys are
  good only on that site's hosts (`KilnCMSWeb.Tenant.serves_org?/2`) and the
  operator's `hostnames:`: a token solved on another site of the deployment was
  solved for somebody else's form. The operator's keys keep the wider rule.
  """
  @spec hostname_allowed?(String.t(), Config.t()) :: boolean()
  def hostname_allowed?(hostname, %Config{source: {:site, org_id}}) when is_binary(hostname),
    do: listed_hostname?(hostname) or KilnCMSWeb.Tenant.serves_org?(hostname, org_id)

  def hostname_allowed?(hostname, %Config{}), do: hostname_allowed?(hostname)

  defp listed_hostname?(hostname) do
    host = hostname |> String.trim_trailing(".") |> String.downcase()
    host in Enum.map(Keyword.get(settings(), :hostnames, []), &String.downcase/1)
  end

  @doc """
  Whether the provider has answered "unavailable" on this node within the
  last `outage_window` (60 s by default).

  While it has, a sign-in or registration that arrives with **no** token is
  treated as the provider being down rather than as a refusal to try: when the
  widget's own script cannot load, legitimate visitors have nothing to submit,
  and refusing them while admitting an attacker who sends junk (which reaches
  the provider and comes back unavailable) would be backwards. The same bounds
  apply to both (`KilnCMS.Challenge.Gate`).

  Node-local and short-lived on purpose: it records what this node saw, and it
  lapses on its own once the provider answers again.
  """
  @spec outage?() :: boolean()
  def outage? do
    case :persistent_term.get(@outage_key, nil) do
      until when is_integer(until) -> System.monotonic_time(:millisecond) < until
      _never -> false
    end
  end

  # Written at most twice a window: `:persistent_term.put/2` is cheap to read
  # and expensive to change, and an outage produces an unavailable answer per
  # attempt.
  defp note_outage do
    now = System.monotonic_time(:millisecond)
    window = positive(:outage_window, :timer.seconds(60))

    case :persistent_term.get(@outage_key, nil) do
      until when is_integer(until) and until - now > div(window, 2) -> :ok
      _stale -> :persistent_term.put(@outage_key, now + window)
    end
  end

  @doc false
  # Test seam: forget an outage this node noted.
  @spec clear_outage() :: :ok
  def clear_outage do
    :persistent_term.erase(@outage_key)
    :ok
  end

  @doc "A threshold or window from the operator's configuration (see the moduledoc)."
  @spec threshold(atom()) :: pos_integer()
  def threshold(:account), do: positive(:account_threshold, 3)

  def threshold(:api_account_ceiling) do
    below_budget = max(KilnCMS.Accounts.AccountThrottle.sign_in_budget() - 1, 1)
    min(positive(:api_account_ceiling, 10), below_budget)
  end

  def threshold(:ip), do: positive(:ip_threshold, 5)
  def threshold(:ip_window), do: positive(:ip_window, :timer.minutes(15))
  def threshold(:ip_closed_after), do: positive(:ip_closed_after, threshold(:ip) * 4)
  def threshold(:registration), do: positive(:registration_threshold, 2)
  def threshold(:registration_window), do: positive(:registration_window, :timer.hours(1))

  @doc """
  Verifies `token` for `action` with the configured provider.

  The token is checked first, with no network call: absent is `:missing`, and
  anything that is not a short printable string is `:malformed`. Then the
  provider is asked, in an unlinked task bounded by `deadline` — a crash or an
  exit is `{:unavailable, :crashed}` and the deadline passing is
  `{:unavailable, :timeout}`, so nothing a provider does can take the sign-in
  down with it. When this node could not run the check it is
  `{:overloaded, reason}` instead (see "When this node cannot run the check"
  above). The provider's answer is read conservatively and its claims
  enforced (see "What the core checks" above).

  `opts`: `:hostname?` (a predicate the reported hostname must satisfy, or
  `nil` to skip the check) and `:remote_ip` (sent only when the operator
  enabled `send_remote_ip`).
  """
  @spec verify(Config.t(), term(), action(), keyword()) :: result()
  def verify(%Config{} = config, token, action, opts \\ []) do
    config |> verify_reporting(token, action, opts) |> elem(0)
  end

  @typedoc "What `verify/4` answers: a pass, or why not."
  @type result ::
          :ok
          | {:error, Kiln.Challenge.Provider.refusal() | :missing | :malformed}
          | {:error,
             {:unavailable, Kiln.Challenge.Provider.unavailable() | :outage | site_fault()}}
          | {:error, {:overloaded, overload()}}

  @typedoc """
  Why a site's own secret (`KilnCMS.Challenge.SiteSettings.secret/1`) was not
  there to check with: it does not decrypt, its row could not be read, or the
  site has since saved other keys. Kept apart from `:not_configured`, which
  with a site's own keys then means only that the provider refused the secret
  (`KilnCMS.Challenge.Gate` alerts the site for some of these and not for
  others, #4017). A provider cannot answer one: it is not in its contract.
  """
  @type site_fault :: :secret_unreadable | :settings_unreadable | :settings_changed

  @typedoc """
  Why this node could not run a check (see "When this node cannot run the
  check" above).
  """
  @type overload ::
          :busy | :too_many_outbound_requests | :lookup_unavailable | :no_socket

  @doc """
  `verify/4`, and the hostname the provider reported the token was solved on
  (`nil` when it reported none or was not asked) — for a log that names the
  host an operator should add to `CHALLENGE_HOSTNAMES`.
  """
  @spec verify_reporting(Config.t(), term(), action(), keyword()) ::
          {result(), String.t() | nil}
  def verify_reporting(%Config{} = config, token, action, opts \\ []) do
    started = System.monotonic_time()

    {result, hostname} =
      case precheck(token) do
        :ok -> ask(config, token, action, opts)
        refused -> {refused, nil}
      end

    # Only sign-in and registration answers hold the probe off: a public form
    # is anonymous, so junk tokens posted to one could otherwise keep the
    # last-answer time fresh and suppress the probe indefinitely.
    if action in [:sign_in, :register] and provider_answered?(token, result),
      do: OutageProbe.note_answer()

    if config.provider == Recaptcha and provider_answered?(token, result),
      do: note_recaptcha_answer(config, result)

    with {:error, {:unavailable, reason}} <- result do
      # A form check never opens the outage window: that window is what lets a
      # tokenless *sign-in* through within its budget, and form posts are
      # anonymous and unthrottled per account — a burst of junk tokens drawing
      # 429s from the provider must not switch sign-in's fail-open on (#2249).
      # Forms hold everything the provider could not answer, so they need no
      # window of their own.
      if action != :form, do: note_outage()

      if reason in [:not_configured | @site_faults], do: log_secret_refused(config)
    end

    # Nothing to note: this node could not run the check, so the provider
    # neither failed nor answered.
    with {:error, {:overloaded, reason}} <- result, do: log_overloaded(reason)

    :telemetry.execute(
      [:kiln_cms, :challenge, :verify, :stop],
      %{duration: System.monotonic_time() - started},
      %{
        provider: provider_id(config),
        action: action,
        result: result_class(result),
        source: source_class(config)
      }
    )

    {result, hostname}
  end

  # The provider itself answered — a pass or a refusal — rather than the
  # precheck refusing the token, the provider being unavailable, or this node
  # failing to ask it.
  defp provider_answered?(token, result) do
    precheck(token) == :ok and not match?({:error, {:unavailable, _}}, result) and
      not match?({:error, {:overloaded, _}}, result)
  end

  @doc """
  Asks the provider whether it is up, for a required sign-in or registration
  that carried no token (`KilnCMS.Challenge.Gate`; see "When the widget
  cannot load" above). `:armed` when it answered unavailable, which turns
  `outage?/0` on; `:healthy` when it gave any real answer; `:skipped` when
  no probe was sent — turned off (`outage_probe: false`), not a built-in
  provider, the window already armed, a real answer to a sign-in or
  registration within the interval,
  another probe within it — or the one sent crashed, or this node could not
  run it.

  Synchronous, under the same `deadline` as a token's check, and sent by at
  most one caller per node per interval: every other caller is answered
  `:skipped` at once. Emits `[:kiln_cms, :challenge, :probe, :stop]` for a
  probe it sent (`%{duration}`, `%{provider, result, armed}`), never the
  secret or the token.
  """
  @spec probe_outage(Config.t()) :: :armed | :healthy | :skipped
  def probe_outage(%Config{} = config) do
    interval = probe_interval()
    url = probe_target(config)

    if settings()[:outage_probe] != false and url != nil and not outage?() and
         not OutageProbe.answered_within?(interval) and OutageProbe.claim(interval),
       do: send_probe(config, url),
       else: :skipped
  end

  defp send_probe(config, url) do
    started = System.monotonic_time()

    # The secret is read here, before the bounded task, as for a token
    # (`ask/4`): a slow key store delays the request, and never counts as the
    # provider timing out, which would arm the window while it is up.
    result =
      case secret() do
        {:ok, secret} ->
          run_check(
            fn post -> Siteverify.probe(url, secret, provider_post(config, post)) end,
            built_in?(config)
          )

        {:error, reason} ->
          secret_error(reason)
      end

    {outcome, class} =
      case result do
        {:error, {:unavailable, reason}} when reason in @probe_arms ->
          note_outage()
          if reason == :not_configured, do: log_secret_refused(config)
          {:armed, reason}

        {:error, {:unavailable, reason}} ->
          {:skipped, reason}

        # Not an answer either. The probe stays used, so it is not sent again
        # by every attempt while this node is short.
        {:error, {:overloaded, reason}} ->
          log_overloaded(reason)
          {:skipped, reason}

        _answered ->
          {:healthy, :healthy}
      end

    :telemetry.execute(
      [:kiln_cms, :challenge, :probe, :stop],
      %{duration: System.monotonic_time() - started},
      %{provider: provider_id(config), result: class, armed: outcome == :armed}
    )

    outcome
  end

  @doc """
  Asks a built-in provider about the secret a site saved, with a token that
  cannot be genuine (`KilnCMS.Challenge.Siteverify.probe/3`), for the "test the
  keys" button. `:refused` when the provider said the secret is wrong,
  `:answered` when it judged the token instead, `:unreachable` when there was no
  answer to read (including when this node could not ask), and `:not_supported`
  for a plugin's provider, which is never called for a token nobody submitted.

  Not `probe_outage/1`: it notes nothing and arms nothing, so what a site admin
  tests can never open the window that lets sign-ins through.
  """
  @spec probe_secret(Config.t(), String.t()) ::
          :answered | :refused | :unreachable | :not_supported
  def probe_secret(%Config{} = config, secret) when is_binary(secret) do
    case probe_target(config) do
      nil ->
        :not_supported

      url ->
        fn post -> Siteverify.probe(url, secret, Siteverify.conclusive(post)) end
        |> run_check(true)
        |> case do
          {:error, {:unavailable, :not_configured}} -> :refused
          {:error, {:unavailable, _reason}} -> :unreachable
          {:error, {:overloaded, _reason}} -> :unreachable
          _judged_the_token -> :answered
        end
    end
  end

  # Only the built-in providers, whose request Kiln writes itself: a plugin's
  # `verify/2` is never called for a token nobody submitted.
  defp probe_target(%Config{provider: provider} = config),
    do: if(built_in?(config), do: provider.verify_url())

  # Above the probe's own deadline with room to spare, so a probe that runs
  # to it has finished before the next may start.
  defp probe_interval,
    do: max(positive(:outage_probe_interval, :timer.seconds(30)), 2 * deadline())

  @doc false
  # The class a result is counted and logged under: never the token, never
  # anything the provider echoed.
  @spec result_class(result()) :: atom()
  def result_class(:ok), do: :passed

  # Counted as they always were: the metric's values are documented.
  def result_class({:error, {:unavailable, reason}}) when reason in @site_faults,
    do: :not_configured

  def result_class({:error, {:unavailable, reason}}) when is_atom(reason), do: reason
  def result_class({:error, {:overloaded, reason}}) when is_atom(reason), do: reason
  def result_class({:error, reason}) when is_atom(reason), do: reason
  def result_class(_other), do: :unknown

  defp precheck(token) when token in [nil, ""], do: {:error, :missing}

  defp precheck(token) when is_binary(token) do
    if byte_size(token) <= @token_max_bytes and String.printable?(token) and
         not String.contains?(token, ["\n", "\r", "\t", <<0>>]),
       do: :ok,
       else: {:error, :malformed}
  end

  defp precheck(_token), do: {:error, :malformed}

  defp ask(config, token, action, opts) do
    case secret(config) do
      {:ok, secret} ->
        test_keys? = test_keys_active?(config, secret)

        provider_opts =
          [
            secret: secret,
            action: action_name(action),
            remote_ip: if(settings()[:send_remote_ip] == true, do: Keyword.get(opts, :remote_ip))
          ] ++ if(test_keys?, do: [test_keys: true], else: [])

        hostname? =
          if test_keys? do
            log_test_keys()
            &(&1 == @test_keys_hostname)
          else
            Keyword.get(opts, :hostname?)
          end

        fn post ->
          config.provider.verify(token, provider_opts ++ [post: provider_post(config, post)])
        end
        |> run_check(built_in?(config))
        |> enforce_claims(action_name(action), hostname?)

      {:error, reason} ->
        {secret_error(config, reason), nil}
    end
  end

  defp secret_error(%Config{source: {:site, _org_id}}, :unreadable),
    do: {:error, {:unavailable, :secret_unreadable}}

  defp secret_error(%Config{source: {:site, _org_id}}, :changed),
    do: {:error, {:unavailable, :settings_changed}}

  defp secret_error(%Config{source: {:site, _org_id}}, :settings_unreadable),
    do: {:error, {:unavailable, :settings_unreadable}}

  defp secret_error(%Config{}, reason), do: secret_error(reason)

  # Turnstile answers a wrong secret with a 400, which `Siteverify` reads as
  # the token being refused. With a site's own keys that would turn every
  # visitor away for a typo in the settings, so there it is read as the secret
  # being refused and the submission is held. Not for the operator's keys: the
  # same reading at sign-in would open the outage window where it is closed. So
  # there the visitor is refused and the operator is told in the log (#4016).
  defp provider_post(%Config{source: {:site, _org_id}} = config, post),
    do: if(built_in?(config), do: Siteverify.secret_refusals(post), else: post)

  defp provider_post(%Config{} = config, post) do
    if built_in?(config),
      do: Siteverify.noticing_secret_refusal(post, fn -> log_secret_rejected(config) end),
      else: post
  end

  defp secret(%Config{source: {:site, _org_id}} = config), do: SiteSettings.secret(config)
  defp secret(%Config{}), do: secret()

  @doc false
  # What a check comes to when its secret could not be read (`reason` is
  # `KilnCMS.Keys.fetch/1`'s): this node having nothing left to read the file
  # with says nothing about the secret, or about the provider.
  @spec secret_error(term()) ::
          {:error, {:unavailable, :not_configured}} | {:error, {:overloaded, :no_socket}}
  def secret_error({:unreadable, _path, posix}) when posix in @nothing_left, do: no_socket()
  def secret_error(_reason), do: {:error, {:unavailable, :not_configured}}

  # Cloudflare's test keys (`KilnCMS.Challenge.Providers.Turnstile`) on a
  # development machine: every clause must hold, and any one failing leaves
  # verification exactly as strict as in production. `:compile_env` is a
  # positive allowlist, so a release (`:prod`) or a build that never set it
  # ignores the flag; `=== true` takes only the boolean the dev config writes.
  # Only the built-in Turnstile module is told, and only when both the site
  # key the page draws and the secret are Cloudflare's published test keys.
  defp test_keys_active?(%Config{descriptor: %Descriptor{module: module}} = config, secret) do
    settings()[:test_keys] === true and
      Application.get_env(:kiln_cms, :compile_env) in [:dev, :test] and
      module == Turnstile and
      Turnstile.test_site_key?(config.site_key) and
      Turnstile.test_secret?(secret)
  end

  defp test_keys_active?(%Config{}, _secret), do: false

  # Said once per node, at the first verification that uses the test keys —
  # not at boot, where it would mean reading the secret (see the moduledoc).
  defp log_test_keys do
    unless :persistent_term.get(@test_keys_logged_key, false) do
      :persistent_term.put(@test_keys_logged_key, true)

      Logger.warning(
        "Human verification is using Cloudflare's test keys; hostnames and actions are " <>
          "not checked against this deployment."
      )
    end

    :ok
  end

  @doc """
  How the operator set `api_sign_in`: `true` or `false` when it is set to a
  boolean, `:unset` when nothing set it, and `:unrecognized` when
  `CHALLENGE_API_SIGN_IN` held a value `KilnCMS.Config.Env` could not read
  (recorded in `:config_warnings`) or the setting is not a boolean.

  `config/0` reads anything but `true` as off, as it always has. The
  difference matters to what the operator is told: the default is due to
  change to `true` with a usable provider in a later release, and only a
  deployment that has not chosen is affected by that
  (`api_sign_in_boot_warning/0`,
  `KilnCMS.Security.Posture.Checks.HumanVerification`).
  """
  @spec api_sign_in_setting() :: boolean() | :unset | :unrecognized
  def api_sign_in_setting do
    case Keyword.get(settings(), :api_sign_in) do
      value when is_boolean(value) ->
        value

      nil ->
        if api_sign_in_unrecognized?(), do: :unrecognized, else: :unset

      _other ->
        :unrecognized
    end
  end

  defp api_sign_in_unrecognized? do
    :kiln_cms
    |> Application.get_env(:config_warnings, [])
    |> Enum.any?(
      &(is_tuple(&1) and tuple_size(&1) >= 2 and elem(&1, 0) == "CHALLENGE_API_SIGN_IN")
    )
  end

  @doc """
  The boot warning for a deployment with a usable provider and sign-in
  challenges on that has not set `CHALLENGE_API_SIGN_IN`, or set it to
  something unreadable, or `nil`. Its default is due to change, so the
  operator is asked to choose now.
  """
  @spec api_sign_in_boot_warning() :: String.t() | nil
  def api_sign_in_boot_warning do
    config = config()
    setting = api_sign_in_setting()

    if config.provider != nil and config.sign_in != :off and
         setting in [:unset, :unrecognized] do
      what =
        if setting == :unset,
          do: "is not set",
          else: "has a value that could not be read"

      "CHALLENGE_API_SIGN_IN #{what}, so POST /api/auth/sign_in is not asked for a " <>
        "human-verification check. A later release will ask it by default whenever a " <>
        "provider is configured. Set CHALLENGE_API_SIGN_IN=true to ask it now, or " <>
        "CHALLENGE_API_SIGN_IN=false to keep today's behaviour."
    end
  end

  @doc """
  The boot warning for `test_keys` set on a build that ignores it (anything
  but `:dev` or `:test`), or `nil`. Read from the setting alone, never the
  secret: such a build never relaxes a check, so this only tells the operator
  the line does nothing.
  """
  @spec test_keys_boot_warning() :: String.t() | nil
  def test_keys_boot_warning do
    if settings()[:test_keys] not in [nil, false] and
         Application.get_env(:kiln_cms, :compile_env) not in [:dev, :test] do
      "`test_keys` is set for KilnCMS.Challenge, but this is not a development build, so " <>
        "it is ignored: Cloudflare's test keys are refused like any other token that was " <>
        "not solved on this deployment. Remove the setting."
    end
  end

  @doc false
  # Loads the server's CA certificates at boot (`KilnCMS.Application`) when a
  # provider is configured, so that a check doesn't have to while this node has
  # nothing left to read them with. OTP keeps them once they have loaded, and
  # tries again each time until they have, so a load that fails here is logged
  # and no more.
  #
  # Boot waits for at most `limit` ms. A load that takes longer is left to
  # finish: OTP reads the file in a process all file access shares, and on
  # macOS runs a program, so stopping the process that asked stops neither.
  #
  # `load` is for the test: a real load that fails, or takes long, can't be had
  # safely in the VM the tests share.
  @spec load_ca_certificates((-> [term()]), non_neg_integer()) ::
          :skipped | :loaded | :failed | :late
  def load_ca_certificates(
        load \\ &:public_key.cacerts_get/0,
        limit \\ @ca_certificates_limit
      ) do
    opts = settings()

    if opts[:disabled] == true or opts[:provider] in [nil, ""],
      do: :skipped,
      else: load |> ca_certificates(limit) |> log_ca_certificates()
  end

  # In a process of its own, with the result as its exit reason, so nothing
  # else from it can reach this one, then or later. `:shutdown` is an exit
  # nothing reports.
  defp ca_certificates(load, limit) do
    {_pid, ref} = spawn_monitor(fn -> exit({:shutdown, ca_certificates(load)}) end)

    receive do
      {:DOWN, ^ref, :process, _pid, {:shutdown, result}} -> result
      {:DOWN, ^ref, :process, _pid, _stopped} -> :failed
    after
      limit ->
        Process.demonitor(ref, [:flush])
        :late
    end
  end

  defp ca_certificates(load) do
    if load.() == [], do: :failed, else: :loaded
  catch
    _kind, _reason -> :failed
  end

  defp log_ca_certificates(:loaded), do: :loaded

  # Not why: OTP's reason doesn't settle it. A bundle it had no descriptor left
  # to read gives the same one (`:enoent`) as one that is unreadable or invalid
  # or, with `cacerts_path` set, missing. On macOS, a program that couldn't be
  # started gives the same one as a program that failed (`:eopnotsupp`).
  defp log_ca_certificates(result) do
    what =
      if result == :late,
        do: "were still loading after the time boot waits for them",
        else: "could not be loaded at boot"

    Logger.warning(
      "Human verification is configured, but this server's CA certificates #{what}. " <>
        "Each check tries again until they have loaded, and one that can't load them " <>
        "counts as the provider being unavailable. Check that this server has a CA " <>
        "bundle, and its open-file limit."
    )

    result
  end

  # Whether the provider is one Kiln ships, by its module: what it does is
  # then Kiln's own code. Never by its id, or by anything else it answers.
  defp built_in?(%Config{provider: provider}), do: provider in Registry.built_in()

  # One bounded check. `fun` gets the `post` a provider sends its requests
  # with and answers what the provider contract says. `post` is the only way
  # out, so it is where lookups, waits for an outbound slot and requests with
  # no socket are counted. `posts_first?` says that calling it is the first
  # thing `fun` does (`outcome/4`).
  defp run_check(fun, posts_first?) do
    deadline = deadline()
    limit = slot_wait(deadline)
    counts = :atomics.new(6, signed: false)

    # Absolute and read before the task starts: whatever else the check does
    # comes out of the same time, and a second request gets no new wait.
    pool = [
      wait_until: System.monotonic_time(:millisecond) + limit,
      on_event: fn event -> count_event(event, &:atomics.add(counts, &1, &2)) end
    ]

    post = fn url, fields ->
      Transport.post_form(url, fields, settings(), pool ++ pool_slots())
    end

    case start_check(fn -> fun.(post) end) do
      {:ok, task} ->
        ended = Task.yield(task, deadline) || Task.shutdown(task, :brutal_kill)
        outcome(ended, read_counts(&:atomics.get(counts, &1)), limit, posts_first?)

      :busy ->
        {:error, {:overloaded, :busy}}
    end
  end

  # `async_nolink/2` raises when the supervisor is at its `max_children` and
  # exits when it is not running. Only the start is caught here: what the
  # check itself does is `outcome/4`'s to read.
  defp start_check(fun) do
    {:ok, Task.Supervisor.async_nolink(task_supervisor(), fun)}
  rescue
    _no_room -> :busy
  catch
    :exit, _not_running -> :busy
  end

  @doc false
  # Adds an event to a check's counts with `add.(count, amount)`. The check can
  # be stopped between any two of these, and a lookup must never look finished
  # before the time it took is known: the start first, then the time, then the
  # address.
  @spec count_event(KilnCMS.SafeFetch.pool_event(), (pos_integer(), non_neg_integer() -> term())) ::
          term()
  def count_event(:waiting, add), do: add.(@waiting, 1)
  def count_event(:acquired, add), do: add.(@acquired, 1)
  def count_event(:resolving, add), do: add.(@resolving, 1)
  def count_event(:no_socket, add), do: add.(@no_socket, 1)

  def count_event({:resolved, ms}, add) do
    add.(@resolved_ms, ms)
    add.(@resolved, 1)
  end

  @doc false
  # A check's counts, read with `read.(count)`. A process the provider started
  # can outlive the task and still be changing them, so what finished
  # (`acquired`, `resolved`) is read first, and what started, the time it took
  # and how it failed only then. A change between two reads can then only look
  # like one more request or lookup still unfinished, a slower lookup, or one
  # more request with no socket. It never hides one.
  @spec read_counts((pos_integer() -> non_neg_integer())) :: map()
  def read_counts(read) do
    acquired = read.(@acquired)
    resolved = read.(@resolved)
    waiting = read.(@waiting)
    resolving = read.(@resolving)
    resolved_ms = read.(@resolved_ms)
    no_socket = read.(@no_socket)

    %{
      waiting: waiting,
      acquired: acquired,
      resolving: resolving,
      resolved: resolved,
      resolved_ms: resolved_ms,
      no_socket: no_socket
    }
  end

  @doc false
  # What a check that `ended` this way (its reply, `nil` at its deadline, or
  # its exit) comes to, given its counts and how long its lookups may take
  # between them.
  #
  # An answer stands, but a check that came back unavailable while one of its
  # requests still had no slot, no address or no socket was not failed by the
  # provider: the provider may have relabeled the error, or given up on the
  # request itself. The time a lookup took is no reason to doubt that answer.
  #
  # `posts_first?` is for a check whose first act is its first request, as a
  # built-in provider's is. The first thing a request does is report that its
  # lookup starts, with nothing to wait for before it. So a check like that,
  # out of time with no lookup started, hadn't begun.
  @spec outcome(term(), map(), non_neg_integer(), boolean()) ::
          {:passed, map()}
          | {:error, Kiln.Challenge.Provider.refusal()}
          | {:error, {:unavailable, Kiln.Challenge.Provider.unavailable()}}
          | {:error, {:overloaded, overload()}}
  def outcome(ended, counts, limit, posts_first? \\ false)

  def outcome({:ok, reply}, counts, _limit, _posts_first?) do
    with {:error, {:unavailable, _reason}} = unavailable <- normalize(reply) do
      cond do
        counts.waiting > counts.acquired -> out_of_slots()
        unresolved?(counts) -> lookup_unavailable()
        no_socket?(counts) -> no_socket()
        true -> unavailable
      end
    end
  end

  # Out of time after a wait, even one that ended with a slot, or after slow
  # lookups, even ones that worked: the provider did not have that time. Nor
  # did it fail a request this node had no socket for.
  def outcome(nil, counts, limit, posts_first?) do
    cond do
      waited?(counts) -> out_of_slots()
      posts_first? and counts.resolving == 0 -> {:error, {:overloaded, :busy}}
      unresolved?(counts) or slow?(counts, limit) -> lookup_unavailable()
      no_socket?(counts) -> no_socket()
      true -> {:error, {:unavailable, :timeout}}
    end
  end

  def outcome({:exit, reason}, counts, limit, _posts_first?) do
    cond do
      waited?(counts) -> out_of_slots()
      stopped?(reason) -> {:error, {:overloaded, :busy}}
      unresolved?(counts) or slow?(counts, limit) -> lookup_unavailable()
      no_socket?(counts) -> no_socket()
      true -> {:error, {:unavailable, :crashed}}
    end
  end

  defp out_of_slots, do: {:error, {:overloaded, :too_many_outbound_requests}}
  defp lookup_unavailable, do: {:error, {:overloaded, :lookup_unavailable}}
  defp no_socket, do: {:error, {:overloaded, :no_socket}}

  defp stopped?({:shutdown, _reason}), do: true
  defp stopped?(reason), do: reason in @stopped

  defp waited?(counts), do: counts.waiting > 0
  defp unresolved?(counts), do: counts.resolving > counts.resolved
  defp slow?(counts, limit), do: counts.resolved_ms > limit
  defp no_socket?(counts), do: counts.no_socket > 0

  @doc false
  # How long a check with this deadline may wait for an outbound slot, in ms,
  # and how long its lookups may take between them before they count as slow.
  @spec slot_wait(pos_integer()) :: non_neg_integer()
  def slot_wait(deadline), do: min(@max_slot_wait, div(deadline, 3))

  # Test seams, not operator settings (as `providers` and `req_options` are):
  # another task supervisor, and the outbound slots to use.
  defp task_supervisor, do: Keyword.get(settings(), :task_supervisor, KilnCMS.TaskSupervisor)

  defp pool_slots do
    case settings()[:pool_slots] do
      nil -> []
      slots -> [slots: slots]
    end
  end

  # A provider answering outside its contract is not an answer. Any refusal
  # the contract does not name — an unknown atom, a string, a tuple, a struct —
  # is still a refusal (`:invalid`), and never `:missing` or `:malformed`,
  # which only `precheck/1` may give: a missing token can be admitted during
  # an outage, and a refused one never is. Only an answer that is neither
  # `{:ok, _}` nor `{:error, _}` (or a crash) counts as the provider failing.
  # A bare `:ok` is tolerated as a pass with no claims.
  defp normalize(:ok), do: {:passed, %{}}
  defp normalize({:ok, claims}) when is_map(claims), do: {:passed, claims}
  defp normalize({:ok, _not_claims}), do: {:passed, %{}}

  defp normalize({:error, {:unavailable, reason}}) when reason in @unavailable,
    do: {:error, {:unavailable, reason}}

  defp normalize({:error, {:unavailable, _unknown}}), do: {:error, {:unavailable, :crashed}}
  defp normalize({:error, reason}) when reason in @refusals, do: {:error, reason}
  defp normalize({:error, _unknown_refusal}), do: {:error, :invalid}
  defp normalize(_other), do: {:error, {:unavailable, :crashed}}

  # The provider said the token is genuine; whether it is genuine *for this
  # deployment and this action* is the core's to decide, from what the
  # provider reported. The predicate can read the tenant table; a raise or an
  # exit there is the check being unavailable rather than a crashed request.
  # It runs in the caller, outside the provider's deadline.
  defp enforce_claims({:passed, claims}, expected_action, check) do
    hostname = claim(claims, :hostname)
    action = claim(claims, :action)

    cond do
      check != nil and not hostname_passes?(check, hostname) ->
        {{:error, :hostname_mismatch}, hostname}

      action != nil and action != expected_action ->
        {{:error, :action_mismatch}, hostname}

      true ->
        {:ok, hostname}
    end
  rescue
    _error -> {{:error, {:unavailable, :crashed}}, nil}
  catch
    :exit, _reason -> {{:error, {:unavailable, :crashed}}, nil}
  end

  defp enforce_claims(result, _expected_action, _check), do: {result, nil}

  # Atom or string keys: a provider decoding JSON may hand its answer on as is.
  defp claim(claims, key) do
    case Map.get(claims, key, Map.get(claims, Atom.to_string(key))) do
      value when is_binary(value) -> value
      _absent -> nil
    end
  end

  defp hostname_passes?(_check, nil), do: false
  defp hostname_passes?(check, hostname), do: check.(hostname) == true

  defp deadline, do: positive(:deadline, @default_deadline)

  defp provider_id(%Config{descriptor: nil}), do: nil
  defp provider_id(%Config{descriptor: descriptor}), do: descriptor.id

  defp source_class(%Config{source: {:site, _org_id}}), do: :site
  defp source_class(%Config{}), do: :operator

  defp action_name(:sign_in), do: "sign_in"
  defp action_name(:register), do: "register"
  defp action_name(:form), do: "form"

  defp off,
    do: %Config{
      provider: nil,
      descriptor: nil,
      site_key: nil,
      sign_in: :off,
      registration: :off,
      api_sign_in: false,
      forms: false
    }

  # Off without a word when the kill switch is on or no provider is named —
  # both are the operator's choice. Named but unusable is logged.
  defp usable_provider(opts) do
    id = opts[:provider]

    if opts[:disabled] == true or id in [nil, ""] do
      :off
    else
      with {:ok, descriptor} <- descriptor(id),
           {:ok, site_key} <- site_key(opts[:site_key]),
           :ok <- secret_source(opts[:secret_key]) do
        {:ok, descriptor, site_key}
      else
        problem -> unusable(id, problem)
      end
    end
  end

  defp site_key(key) when is_binary(key) and key != "", do: {:ok, key}
  defp site_key(_missing), do: :no_site_key

  # Whether a secret is *configured*, without reading it: this runs on every
  # auth page and several times per sign-in, and a read that failed once must
  # not switch the feature off for that request (it would admit the attempt
  # with no challenge). The secret is read when a token is verified, and a
  # failed read there is `:unavailable` — the bounded fail-open, not "off".
  defp secret_source({:env, %{"var" => var}}) when is_binary(var) do
    if System.get_env(var, "") |> String.trim() == "", do: :no_secret, else: :ok
  end

  defp secret_source({:file, %{"path" => path}}) when is_binary(path) and path != "", do: :ok
  defp secret_source(_other), do: :no_secret

  # Named but not usable: off, and said so (at most once a minute per node).
  defp unusable(id, problem) do
    if log_allowed?() do
      Logger.warning(unusable_message(id, problem))
    end

    :off
  end

  defp unusable_message(id, problem) do
    what =
      case problem do
        :unknown_provider ->
          "names no installed provider (installed: #{Enum.join(Registry.ids(), ", ")})"

        {:invalid_provider, problems} ->
          "names a provider that does not meet the provider contract: " <>
            Enum.join(problems, "; ")

        :no_site_key ->
          "has no site key (CHALLENGE_SITE_KEY)"

        _secret_error ->
          "has no usable secret key (CHALLENGE_SECRET_KEY or CHALLENGE_SECRET_KEY_FILE)"
      end

    "Human verification is configured (CHALLENGE_PROVIDER=#{inspect(id)}) but #{what}; " <>
      "no challenge will be required until it is fixed."
  end

  @doc """
  The provider id the operator named, and whether its site key and secret
  are both set, for the System page (#2508): `{:selected, id, :ok}`,
  `{:selected, id, :keys_missing}`, or `:none` when no provider is named or
  the kill switch is on.

  Read from the settings, not from `config/0`: that answers a provider whose
  key is missing as off, the same as one nobody named. Whether a provider
  answers to `id` is not checked here (`provider_problem/0` says so), and
  the secret is not read, only whether one is configured.
  """
  @spec selection() :: {:selected, String.t(), :ok | :keys_missing} | :none
  def selection do
    opts = settings()
    id = opts[:provider]

    if opts[:disabled] == true or id in [nil, ""] do
      :none
    else
      keys? =
        match?({:ok, _key}, site_key(opts[:site_key])) and
          secret_source(opts[:secret_key]) == :ok

      {:selected, id, if(keys?, do: :ok, else: :keys_missing)}
    end
  end

  @doc """
  Why the provider the operator named cannot be used — no installed provider
  answers to the id, or it fails `Kiln.Challenge.Provider.conformance/1` — as
  a sentence for the boot log, or `nil` when it can (or none is named, or the
  kill switch is on). Missing keys are not reported here: they are logged
  when a page first asks.
  """
  @spec provider_problem() :: String.t() | nil
  def provider_problem do
    opts = settings()
    id = opts[:provider]

    if opts[:disabled] == true or id in [nil, ""] do
      nil
    else
      case descriptor(id) do
        {:ok, _descriptor} -> nil
        problem -> unusable_message(id, problem)
      end
    end
  end

  @doc """
  Reads `CHALLENGE_PROVIDER`-style input: trimmed and downcased, then held to
  the id format (`Kiln.Challenge.Provider`). `:unset` for blank. Whether a
  provider answers to the id is decided later, when it is resolved, because
  a plugin's provider is not known to runtime configuration.
  """
  @spec parse_provider_id(String.t() | nil) :: {:ok, String.t()} | :unset | :invalid
  def parse_provider_id(raw) when is_binary(raw) do
    case raw |> String.trim() |> String.downcase() do
      "" -> :unset
      id -> if Regex.match?(@provider_id, id), do: {:ok, id}, else: :invalid
    end
  end

  def parse_provider_id(nil), do: :unset

  # The provider refused the secret, or it could not be read: every check now
  # fails open (within its bounds) until an operator fixes it, so say so
  # loudly — at most once a minute per node.
  defp log_secret_refused(%Config{source: {:site, org_id}} = config) do
    SiteSettings.log_once(
      org_id,
      :secret,
      "its secret key for #{provider_id(config)} was refused by the provider, could not be " <>
        "read, or had just been changed. The site's form submissions are held for review " <>
        "until its keys work again (/editor/human-verification on that site)."
    )
  end

  defp log_secret_refused(config) do
    allowed? =
      match?(
        {:allow, _count},
        KilnCMS.Accounts.ThrottleStore.Local.hit(
          :challenge_secret_refused_logged,
          :timer.minutes(1),
          1
        )
      )

    if allowed? do
      Logger.error(
        "Human verification (#{provider_id(config)}) could not use its secret key: " <>
          "it was refused by the provider or could not be read. Checks fail open within " <>
          "their bounds until CHALLENGE_SECRET_KEY / CHALLENGE_SECRET_KEY_FILE is fixed."
      )
    end

    :ok
  end

  # The provider said that the operator's secret is wrong, in an answer that is
  # read as the visitor being refused (`provider_post/2`). At most once a minute
  # per node. Runs inside the check, so nothing here may raise: a check that
  # crashes counts as the provider being down, which lets sign-ins through.
  defp log_secret_rejected(config) do
    if secret_rejected_loggable?() do
      Logger.error(
        "Human verification (#{provider_id(config)}): the provider says the secret key is " <>
          "wrong, so nobody who must pass the check can sign in, register or send a form. " <>
          "Correct CHALLENGE_SECRET_KEY and restart, or the file CHALLENGE_SECRET_KEY_FILE " <>
          "names. It must belong to the same widget as CHALLENGE_SITE_KEY."
      )
    end

    :ok
  end

  defp secret_rejected_loggable? do
    match?(
      {:allow, _count},
      KilnCMS.Accounts.ThrottleStore.Local.hit(
        :challenge_secret_rejected_logged,
        :timer.minutes(1),
        1
      )
    )
  rescue
    # The node-local table is not running: say it rather than nothing.
    ArgumentError -> true
  end

  # reCAPTCHA answers a wrong secret key with `invalid-input-response`, the
  # code for a bad token, so `log_secret_refused/1` never fires and every
  # check is refused as `:invalid` (#2508). Counted per node in a fixed
  # window: when every one of at least `@all_invalid_min` answers in it is
  # `:invalid`, say what that most likely means, at most once per window.
  # Only answers Google gave count: a token the precheck refused, or a check
  # the provider or this node could not run, says nothing about the secret.
  #
  # The answers that were *not* invalid are counted, not the invalid ones:
  # two counters that each pick their own window cannot drift apart into a
  # window where they never compare equal, and concurrent checks cannot skip
  # the call that crosses the minimum.
  @all_invalid_window :timer.minutes(5)
  @all_invalid_min 20

  # A site's own keys are counted apart from the operator's and from every
  # other site's: one site's wrong secret says nothing about the operator's, and
  # its refusals must not hide, or look like, theirs.
  defp note_recaptcha_answer(config, result) do
    local = KilnCMS.Accounts.ThrottleStore.Local
    answers = local.inc({:challenge_recaptcha_answers, config.source}, @all_invalid_window)
    not_invalid = {:challenge_recaptcha_not_invalid, config.source}

    if result != {:error, :invalid}, do: local.inc(not_invalid, @all_invalid_window)

    if answers >= @all_invalid_min and local.get(not_invalid, @all_invalid_window) == 0 and
         match?(
           {:allow, _count},
           local.hit(
             {:challenge_recaptcha_all_invalid_logged, config.source},
             @all_invalid_window,
             1
           )
         ) do
      Logger.warning(all_invalid_message(config, answers))
    end

    :ok
  rescue
    # The node-local table is not running: nothing to count with.
    ArgumentError -> :ok
  end

  defp all_invalid_message(%Config{source: {:site, org_id}}, answers) do
    "Human verification for site #{org_id} (recaptcha, its own keys): all #{answers} reCAPTCHA " <>
      "checks Google answered on this node in the current 5-minute window were refused as " <>
      "invalid. The most likely cause is a wrong secret key: Google answers one with the same " <>
      "code as a bad token. Check the site's keys at /editor/human-verification on that site."
  end

  defp all_invalid_message(%Config{}, answers) do
    "Human verification (recaptcha): all #{answers} reCAPTCHA checks Google answered on " <>
      "this node in the current 5-minute window were refused as invalid, so nobody who " <>
      "must pass the check can sign in, register or send a form. The most likely cause " <>
      "is a wrong CHALLENGE_SECRET_KEY: Google answers a wrong secret with " <>
      "invalid-input-response, the same code as a bad token. Check that the secret " <>
      "belongs to the same reCAPTCHA v2 key as CHALLENGE_SITE_KEY. If it does, the " <>
      "tokens came from a v3 key, or were junk sent by a script (to a public form, say) " <>
      "while no real visitor passed."
  end

  # Says what this node was short of, and never that the provider failed. At
  # most once a minute per node; nothing of the attempt is logged.
  defp log_overloaded(reason) do
    allowed? =
      try do
        match?(
          {:allow, _count},
          KilnCMS.Accounts.ThrottleStore.Local.hit(
            :challenge_overloaded_logged,
            :timer.minutes(1),
            1
          )
        )
      rescue
        ArgumentError -> true
      end

    if allowed? do
      Logger.error(
        "Human verification could not run on this node (#{reason}): #{overload(reason)}. " <>
          "This is not counted as the provider failing. A sign-in or registration that " <>
          "needs the check is refused, unless the provider was already failing, and a " <>
          "form submission is held."
      )
    end

    :ok
  end

  defp overload(:busy),
    do:
      "KilnCMS.TaskSupervisor had no room for the check, or was not running, or the " <>
        "check was stopped before it could ask the provider"

  defp overload(:too_many_outbound_requests),
    do: "every outbound request slot (KilnCMS.SafeFetch) was taken"

  defp overload(:lookup_unavailable),
    do:
      "the lookup for the provider's host failed, took too long, or gave no address " <>
        "Kiln may connect to. Check that this server can resolve it"

  defp overload(:no_socket),
    do:
      "there was no file descriptor, port, address or memory left to connect to the " <>
        "provider, or to read the secret key's file. Check this server's open-file " <>
        "limit, the VM's port limit, and its free memory and network ports"

  defp log_allowed? do
    match?(
      {:allow, _count},
      KilnCMS.Accounts.ThrottleStore.Local.hit(:challenge_unusable_logged, :timer.minutes(1), 1)
    )
  rescue
    ArgumentError -> true
  end

  @doc "The providers an operator may name (`KilnCMS.Challenge.Registry.providers/0`)."
  @spec providers() :: [module()]
  def providers, do: Registry.providers()

  # Resolved and checked at most once per node for each provider id and
  # `providers:` value — the only parts that can change after boot (the
  # plugin list is fixed per build). One term holding an entry per id, because
  # the operator's provider and the sites' are in use at the same time (#2505)
  # and a single slot would be rewritten on every other request. It stays small:
  # an id gets here only as the operator's or as one of `site_providers/0`. Two
  # processes adding an entry at once can drop one, which is resolved again.
  defp descriptor(id) do
    providers = Keyword.get(settings(), :providers, [])
    memo = :persistent_term.get(@descriptor_key, nil)

    case memo do
      {^providers, %{^id => resolved}} ->
        resolved

      _missing ->
        resolved = resolve(id)
        known = if match?({^providers, _known}, memo), do: elem(memo, 1), else: %{}
        :persistent_term.put(@descriptor_key, {providers, Map.put(known, id, resolved)})
        resolved
    end
  end

  defp resolve(id) do
    with {:ok, module} <- Registry.fetch(id),
         {:ok, description} <- Kiln.Challenge.Provider.describe(module) do
      {:ok, to_descriptor(module, description)}
    else
      :error -> :unknown_provider
      {:error, problems} -> {:invalid_provider, problems}
    end
  rescue
    error -> {:invalid_provider, [KilnCMS.FetchError.message(error)]}
  end

  defp to_descriptor(module, %{id: id, label: label, widget: widget, csp_sources: csp}) do
    browser =
      Map.take(widget, [
        :script_url,
        :global,
        :api,
        :render_options,
        :action_option,
        :onload_param,
        :interactive
      ])
      |> Map.put(:blocker_hosts, blocker_hosts(csp))

    fingerprint =
      :crypto.hash(:sha256, :erlang.term_to_binary(browser, [:deterministic]))
      |> Base.url_encode64(padding: false)
      |> binary_part(0, 12)

    struct!(
      Descriptor,
      widget
      |> Map.merge(%{
        id: id,
        label: label,
        module: module,
        csp: csp,
        blocker_hosts: browser.blocker_hosts,
        fingerprint: fingerprint
      })
    )
  end

  # The hosts a content blocker would have to allow for the widget to load:
  # where its script comes from and where its frame does. `describe/1` has
  # already held every source to `https://host[:port][/path]`.
  defp blocker_hosts(csp) do
    (csp.script_src ++ csp.frame_src)
    |> Enum.map(&(URI.parse(&1).host || ""))
    |> Enum.map(&String.downcase/1)
    |> Enum.reject(&(&1 == ""))
    |> Enum.uniq()
  end

  @doc false
  # Test seam: forget the memoised provider (and the registry's response
  # fields), so a test that redefines what a provider answers sees it — and
  # that the test-key line was logged.
  @spec reset_cache() :: :ok
  def reset_cache do
    :persistent_term.erase(@descriptor_key)
    :persistent_term.erase(@test_keys_logged_key)
    Registry.reset()
  end

  defp secret do
    case KilnCMS.Keys.fetch(:challenge_secret) do
      {:ok, secret} ->
        case String.trim(secret) do
          "" -> {:error, :no_key}
          trimmed -> {:ok, trimmed}
        end

      error ->
        error
    end
  end

  defp mode(value, allowed, _default) when is_atom(value) and not is_nil(value) do
    if value in allowed, do: value, else: :off
  end

  defp mode(nil, _allowed, default), do: default
  defp mode(_other, _allowed, _default), do: :off

  defp positive(key, default) do
    case settings()[key] do
      value when is_integer(value) and value > 0 -> value
      _unset -> default
    end
  end

  defp settings, do: Application.get_env(:kiln_cms, __MODULE__, [])
end
