# credo:disable-for-this-file Credo.Check.Refactor.CyclomaticComplexity
# credo:disable-for-this-file Credo.Check.Refactor.Nesting
# credo:disable-for-this-file Credo.Check.Refactor.CondStatements
defmodule KilnCMSWeb.Tenant do
  @moduledoc """
  Web-layer tenant resolution (epic #336).

  A request's organization is derived from its **host**:

    0. with `KILN_CONSOLE_HOST` set, a console host: the bare console host is
       the default org's console, `acme.<console host>` is org `acme`'s
       (#1688, `KilnCMSWeb.Plugs.ConsoleHost`),
    1. a subdomain of the configured base host (`acme.example.com` → org `acme`),
    2. else an exact custom domain (`www.acme.com`),
    3. else the **default org** (bare base host / `localhost` / IP / unknown) — so
       an existing single-host install keeps serving the default org unchanged.

  Step 3 is the single-host convenience, and on a multi-tenant deployment it is
  the wrong answer: any request carrying an unrecognised `Host` gets the default
  org's content, branding and analytics. `TENANT_STRICT_HOST=true` (#563) drops
  that fallback — an unresolvable host is refused instead. Unset, it is on
  exactly when more than one organization exists (#1547), so a single-host
  install keeps its fallback and a multi-tenant one loses it without being told
  to. `true` forces it on everywhere; `false` keeps the fallback only while
  there is one organization (#1662). See `strict_host?/0`.

  `fetch_org/1` is the single resolver — `{:ok, org}`, `:error` under strict
  matching, or `:unavailable` when the lookup itself failed on a host strict
  matching would have refused anyway — shared by `KilnCMSWeb.Plugs.SetTenant`
  (from `conn.host`), the LiveView `:assign_current_org` on_mount hook (from
  the socket's `host_uri`) and all three sockets (`GraphqlSocket`,
  `BridgeSocket`, `CollabSocket`, from the connect URI via
  `fetch_org_from_connect_info/1`). `resolve_org/1` is the never-failing form,
  for callers with no way to reject a request. Lookups are Cachex-cached so
  resolution isn't a DB hit per request.

  ## What strict matching does not cover

  It gates what the **router** serves, plus the sockets listed above. One thing
  sits outside it by design, and it carries no org-scoped reads:

    * `Plug.Static` — both static mounts (including `/uploads` under the local
      storage adapter) run earlier in the endpoint and halt on a match, so an
      asset URL answers on any host. Asset keys are unguessable UUIDs, and
      putting tenant resolution ahead of static would buy two DB lookups per
      asset request; treat media URLs as host-agnostic, as they would be behind
      a CDN.

  `/ws/collab` was a second until #655: it resolved no host at all, and its
  `Phoenix.Token` is per **editor session** rather than per document, so the
  topic and not tenancy was what scoped it. It now resolves its tenant like the
  other two, and every join authorizes the document under it.

  A **connected** LiveView mount was a third until #654 — not because it
  resolved no host, but because it resolved the *client's*: `socket.host_uri` is
  rebuilt from the join payload rather than from a `Host` header, so strict or
  not, the client named its own org. `/live` now carries `connect_info: [:uri]`
  like the other three, and `:assign_current_org` resolves from the socket's own
  request URI, refusing a claim that names a different org
  (`HostMismatchError`). All four socket families now agree: the tenant is the
  one the transport connected on, never the one the payload asks for.

  ## The `:current_org` assign

  `current_org_id/1` reads the resolved org back off a conn/socket's
  `:current_org` assign, and **raises** when that assign is missing rather than
  quietly reading the default org — see `current_org/1`.
  """
  alias KilnCMS.Accounts
  alias KilnCMSWeb.Tenant.OrgCount

  require Logger

  defmodule UnknownHostError do
    @moduledoc """
    Raised when a request's `Host` matches no organization and strict host
    matching is on (`TENANT_STRICT_HOST`, #563).

    Used on the LiveView mount path, where raising is the only way to refuse:
    `plug_status: 404` puts it in the range LiveView's channel turns
    into a client reload rather than a process crash, and on a disconnected
    mount `render_errors` turns it into a plain not-found rather than a 500.
    `KilnCMSWeb.Plugs.SetTenant` answers HTTP requests directly instead of
    raising — see its moduledoc for why.

    The offending host is kept on the struct (and in the message) so the
    operator configuring a new tenant can see which host missed.
    """
    defexception [:host, :message, plug_status: 404]

    @impl true
    def exception(opts) when is_list(opts) do
      host = opts[:host]

      opts
      |> Keyword.put_new(:message, "no organization is configured for host #{inspect(host)}")
      |> then(&struct!(__MODULE__, &1))
    end

    def exception(message) when is_binary(message), do: %__MODULE__{message: message}
  end

  defmodule UnavailableError do
    @moduledoc """
    Raised when a request's host could not be resolved because the lookup
    **failed** — Postgres down — rather than because it matches no organization
    (#1124 separated the two; `KilnCMSWeb.Tenant.fetch_org/1` returns
    `:unavailable`).

    Only reachable under `TENANT_STRICT_HOST` and off the canonical base host:
    everywhere else a failed read falls back to the default org, because
    everywhere else an unresolvable host does.

    `plug_status: 503`, and the difference from `UnknownHostError`'s 404 is the
    entire point — the host may well exist, and 404 is what a CDN caches, an
    uptime monitor pages a tenant about, and a search engine deindexes on.

    That status also puts the raise *outside* the range LiveView's channel turns
    into a client reload, so a mount costs a crash report instead. Deliberate:
    reloading would only re-run the same failed resolution through `SetTenant`
    for the same 503, and unlike a made-up-host probe — which this must never be
    confused with, hence the deliberately quiet 404 there — an outage is
    something the operator wants reported. It is bounded by the outage, not by
    what a client chooses to send.
    """
    defexception [:host, :message, plug_status: 503]

    @impl true
    def exception(opts) when is_list(opts) do
      host = opts[:host]

      opts
      |> Keyword.put_new(
        :message,
        "the organization for host #{inspect(host)} could not be resolved; the lookup failed"
      )
      |> then(&struct!(__MODULE__, &1))
    end

    def exception(message) when is_binary(message), do: %__MODULE__{message: message}
  end

  defmodule HostMismatchError do
    @moduledoc """
    Raised when a **connected** LiveView mount claims a host belonging to a
    different organization than the one the socket actually connected on (#654).

    `socket.host_uri` on a connected mount is rebuilt from the client's join
    payload, not from a validated `Host` header, and `check_origin` admits every
    subdomain of the base host — so left alone the client picks its own
    `:current_org`. `KilnCMSWeb.LiveUserAuth.on_mount(:assign_current_org, ...)`
    resolves from `connect_info[:uri]`, the socket's own request URI, and raises
    this when the claim names someone else.

    The comparison is by resolved **org**, not by host string. Two spellings of
    one org's host are not a mismatch, and treating them as one would 404 the
    LiveView surface of any deployment behind a `Host`-rewriting proxy, on an
    IPv6 literal, or on a custom domain reached by its subdomain.

    `plug_status: 404` for the same reason `UnknownHostError` carries it: it puts
    the raise in the range LiveView's channel turns into a client reload
    rather than a process crash, so a probe costs no crash report. It is a 404
    and not a 403 deliberately — the answer to "does this socket belong here" is
    the answer to "is there anything here for you", and the two must not be
    distinguishable.
    """
    defexception [:claimed, :connected, :message, plug_status: 404]

    @impl true
    def exception(opts) when is_list(opts) do
      # Built field by field rather than through `struct!/2` over the opts: an
      # unrecognised key there would raise `KeyError` inside the channel's
      # rescue, and a `KeyError` is a 500 — turning the deliberately quiet 404
      # into a crash report per probe, which is the one thing the status buys.
      claimed = opts[:claimed]
      connected = opts[:connected]

      %__MODULE__{
        claimed: claimed,
        connected: connected,
        message:
          opts[:message] ||
            "LiveView mount claimed host #{inspect(claimed)}, " <>
              "which is not the organization it connected on (#{inspect(connected)})"
      }
    end

    def exception(message) when is_binary(message), do: %__MODULE__{message: message}
  end

  @doc "The current organization id from a conn/socket assign. Raises if unresolved."
  @spec current_org_id(map()) :: Ash.UUID.t()
  def current_org_id(assigns), do: current_org(assigns).id

  @doc """
  The current org struct from a conn/socket's `:current_org` assign.

  Raises `ArgumentError` when the assign is absent. It used to fall back to the
  default org, which made a forgotten `SetTenant` plug or `:assign_current_org`
  on_mount into a silent wrong-tenant read in production instead of a loud
  failure in test (#563). Every conn that reaches a controller has the assign —
  `SetTenant` runs in the endpoint, ahead of the router — and so does every
  `live_session` under `KilnCMSWeb.Router` that mounts the hook.

  It is **not** universal, and callers outside a resolved request must not reach
  for this: a function component rendered from an error page or a mailer
  preview, a `live_isolated/3` test, an AshAdmin route under `dev_routes`. Those
  want `KilnCMS.Accounts.default_org/0` explicitly — see the fallback spelled
  out in `KilnCMSWeb.Layouts`'s console nav.
  """
  @spec current_org(map()) :: Accounts.Organization.t()
  def current_org(%{assigns: %{current_org: %Accounts.Organization{} = org}}), do: org

  def current_org(other) do
    raise ArgumentError, """
    KilnCMSWeb.Tenant.current_org/1 called without a resolved :current_org assign.

    Got: #{describe(other)}

    A conn gets the assign from KilnCMSWeb.Plugs.SetTenant (endpoint-level, so
    it precedes every pipeline); a LiveView socket gets it from the
    {KilnCMSWeb.LiveUserAuth, :assign_current_org} on_mount hook, which every
    live_session must list. Add the missing hook rather than defaulting — a
    default-org read on a tenant site serves the wrong site's content (#563).

    If this caller genuinely has no request context, use
    KilnCMS.Accounts.default_org/0 explicitly.
    """
  end

  @doc """
  Note on `conn` that its site is about to be resolved. For
  `KilnCMSWeb.Plugs.SetTenant`; read back with `resolution_began/1`.
  """
  @spec put_resolution_began(Plug.Conn.t()) :: Plug.Conn.t()
  def put_resolution_began(conn),
    do: Plug.Conn.put_private(conn, :kiln_resolution_began, KilnCMS.Cache.FillGuard.begin())

  @doc """
  The `KilnCMS.Cache.FillGuard` token taken before this request's site was
  resolved, or `nil` for a conn that never went through
  `KilnCMSWeb.Plugs.SetTenant`.

  Pass it as `KilnCMS.Cache.fetch/4`'s `:began` when the cached body is built
  from `current_org/1` or anything else the request read before the fetch. A
  sitemap holds the site's domain: without the token, a request that resolved
  the site just before a domain change would store a sitemap of the old domain
  just after it.
  """
  @spec resolution_began(Plug.Conn.t()) :: integer() | nil
  def resolution_began(conn), do: conn.private[:kiln_resolution_began]

  # Enough to identify the caller, and nothing more. The argument is normally a
  # conn or a socket, whose `inspect/1` prints request headers — so this message,
  # which ends up in logs and in Sentry, must never carry the value itself.
  defp describe(%{assigns: assigns}) when is_map(assigns),
    do: "a conn/socket whose assigns are #{inspect(Map.keys(assigns))}"

  defp describe(%{__struct__: mod}), do: "a #{inspect(mod)} with no :assigns"
  defp describe(_), do: "a value with no :assigns, so not a conn or socket"

  @doc """
  The given org's own absolute base URL (scheme + host [+ port]), for building
  public-facing URLs (canonical tags, JSON-LD, sitemap, `llms.txt`, static
  export). A `custom_domain` always wins (even on the default org — an
  operator can vanity-domain the pre-existing single-tenant site without
  touching `:public_base_url`); otherwise the default org keeps the
  deployment-global `:public_base_url` and every other org gets that same
  scheme/port with `<slug>.<base_host>` substituted in.

  Accepts an `%Organization{}`, a bare org id, or `nil` (→ the global default).
  """
  @spec base_url(Accounts.Organization.t() | Ash.UUID.t() | nil) :: String.t()
  def base_url(%Accounts.Organization{} = org) do
    cond do
      is_binary(org.custom_domain) -> with_host(global_base_url(), org.custom_domain)
      org.id == Accounts.default_org_id() -> global_base_url()
      true -> with_host(global_base_url(), "#{org.slug}.#{base_host()}")
    end
  end

  def base_url(nil), do: global_base_url()

  def base_url(org_id) when is_binary(org_id) do
    if org_id == Accounts.default_org_id() do
      global_base_url()
    else
      # authorize?: false — URL construction for a caller-supplied org id, no
      # actor in hand (jobs, mailers, delivery). `Organization` reads are
      # admin-or-member; only slug/custom_domain are used, both public by
      # construction (they ARE the site's hostname).
      case Accounts.get_organization(org_id, authorize?: false) do
        {:ok, org} ->
          base_url(org)

        _ ->
          Logger.warning("KilnCMSWeb.Tenant.base_url/1: unknown org id #{org_id}")
          global_base_url()
      end
    end
  end

  @doc """
  Every `KilnCMS.Cache.Hosts` key `org` can be cached under, normalized as
  `fetch_org/1` normalizes a host before it reads that cache: its custom
  domain, `<slug>.<base host>`, `<slug>.<console host>` when a console host is
  set, and, for the default org, the base host and the console host. The base
  host's entry is also the default-org fallback an unmatched host reads.

  For dropping a changed org's resolutions (#3194,
  `KilnCMS.Accounts.Changes.BustSiteUrls`); a key that is not cached is a no-op.
  """
  @spec host_cache_keys(Accounts.Organization.t()) :: [String.t()]
  def host_cache_keys(%Accounts.Organization{} = org) do
    base = base_host()
    console = KilnCMSWeb.Plugs.ConsoleHost.console_host()

    slug_hosts =
      if is_binary(org.slug) and org.slug != "",
        do: Enum.map([base | List.wrap(console)], &"#{org.slug}.#{&1}"),
        else: []

    default_hosts =
      if org.id == Accounts.default_org_id(), do: [base | List.wrap(console)], else: []

    (List.wrap(org.custom_domain) ++ slug_hosts ++ default_hosts)
    |> Enum.map(&normalize/1)
    |> Enum.reject(&(&1 == ""))
    |> Enum.uniq()
  end

  @doc """
  `url` as an absolute URL on the given org's own host, or `nil`.

  The one absolutizer for page-advertised URLs that crawlers and link-preview
  bots fetch from somewhere other than the page (`og:image`, `twitter:image`,
  the JSON-LD `image`, #2258). Those consumers resolve a relative URL against
  nothing useful, so a relative value is as good as no tag.

    * blank or non-string → `nil`
    * an absolute `http://` / `https://` URL → returned as is (trimmed)
    * a site-relative path (`/uploads/x.png`) → prefixed with `base_url/1`
    * a relative path with a `nil` org → `nil`: there is no host to put it
      on, and a wrong host in a link preview is worse than no tag (#560)
    * anything else (`//host`, `javascript:`, `uploads/x`) → `nil`

  Accepts an `%Organization{}` or a bare org id, like `base_url/1`.
  """
  @spec absolute_url(Accounts.Organization.t() | Ash.UUID.t() | nil, term()) :: String.t() | nil
  def absolute_url(org, url) when is_binary(url) do
    trimmed = String.trim(url)

    cond do
      absolute_http?(trimmed) -> trimmed
      is_nil(org) -> nil
      site_path?(trimmed) -> String.trim_trailing(base_url(org), "/") <> trimmed
      true -> nil
    end
  end

  def absolute_url(_org, _url), do: nil

  defp absolute_http?(url) do
    case URI.parse(url) do
      %URI{scheme: scheme, host: host}
      when scheme in ["http", "https"] and is_binary(host) and host != "" ->
        true

      _ ->
        false
    end
  end

  defp site_path?("//" <> _), do: false
  defp site_path?("/" <> _), do: true
  defp site_path?(_), do: false

  defp global_base_url,
    do: Application.get_env(:kiln_cms, :public_base_url, "http://localhost:4000")

  defp with_host(base_url, host),
    do: base_url |> URI.parse() |> Map.put(:host, host) |> URI.to_string()

  @doc """
  Whether an unresolvable request host is rejected rather than served the
  default org (`TENANT_STRICT_HOST`, #563).

  Three settings (#1547), from `strict_host_setting/0`:

    * `true` — always strict.
    * `:auto` (unset — the default) — strict if and only if more than one
      organization exists. With one org, "an unknown Host is served the
      default org" describes the only org there is, which is what a
      single-host install is served through (bare `localhost`, an IP, the load
      balancer's health-check host). With two, it serves an unrecognized Host
      another tenant's site.
    * `false` — lenient while there is one organization, and **still strict
      once there are two** (#1662). Until 0.12 this was "never strict", which
      left an explicit `false` on a multi-org deployment serving an
      attacker-chosen `Host` another tenant's site. That is no longer
      honoured: the only thing `false` still changes is that a count nobody
      could read (`:unknown`, boot with the database down) stays lenient
      rather than failing closed, as it did before. Kiln says loudly that the
      setting is being ignored — at boot, on the second org's create, and on
      `/editor/system` (`strict_host_false_ignored?/0`). There is deliberately
      no escape hatch: a host a multi-org deployment should answer on can be
      given to an organization (a subdomain or a `custom_domain`, the default
      org included) or redirected to one at the proxy, the apex and the
      console host are never refused, and the health probes and payment
      webhook are exempt.

  Runs on every request, so auto and `false` read a cached verdict rather than
  counting — see `KilnCMSWeb.Tenant.OrgCount` for how it is kept current across
  nodes, and for why a count nobody has managed to read yet (`:unknown`) counts
  as strict under auto.

  Read at request time, not compile time, so a release changes it with a
  restart and no rebuild.
  """
  @spec strict_host?() :: boolean()
  def strict_host? do
    case strict_host_setting() do
      true -> true
      :auto -> KilnCMSWeb.Tenant.OrgCount.verdict() != :single
      false -> KilnCMSWeb.Tenant.OrgCount.verdict() == :multi
    end
  end

  @doc """
  The configured `TENANT_STRICT_HOST`: `true`, `false`, or `:auto` when unset.

  Anything that is not a boolean is `:auto`. `KilnCMS.Config.Env.fetch/1`
  already leaves an unrecognized `TENANT_STRICT_HOST` spelling unset, so this
  only matters for an overlay's own `config :kiln_cms, :tenant_strict_host`,
  and auto is the default that value would otherwise have replaced.
  """
  @spec strict_host_setting() :: boolean() | :auto
  def strict_host_setting do
    case Application.get_env(:kiln_cms, :tenant_strict_host, :auto) do
      explicit when is_boolean(explicit) -> explicit
      _auto -> :auto
    end
  end

  @doc """
  Whether this deployment is serving the default org to unrecognized hosts while
  more than one organization exists (#660).

  The fallback is right for the single-host install it exists for: with one org,
  "an unknown Host is served the default org" describes the only org there is.
  The moment a second one exists it becomes a live misconfiguration — an
  unrecognized Host, an IP, or an attacker-supplied header is served *another
  tenant's* content, branding and analytics.

  Since #1547 an unset `TENANT_STRICT_HOST` closes this gap by itself, and
  since #1662 an explicit `false` no longer holds it open either: a `:multi`
  verdict refuses unknown hosts whatever the setting. What is left is a node
  that has not yet heard about the second org (`KilnCMSWeb.Tenant.OrgCount`
  recounts every 30 seconds to catch that, #1654) — which is why the predicate
  asks the *effective* `strict_host?/0` rather than the setting.
  `/editor/system` shows it; the operator-facing message for an explicit
  `false` is `strict_host_false_ignored?/0`'s.

  Deliberately **not** gated on `:multitenancy_enabled`. That flag is a create
  kill switch and nothing in the routing path reads it — an operator with three
  orgs who sets it to `false` to refuse a fourth still has every unrecognized
  Host landing on the default org, and gating on it would silence all three
  warnings for exactly the deployment that needs them.
  """
  @spec strict_host_gap?() :: boolean()
  def strict_host_gap?, do: gap?(org_count())

  @doc """
  The pure half of `strict_host_gap?/0`: the verdict for an already-known count.

  Split out to be testable. `Organization` has no destroy action, so a test
  cannot get the table below the seeded default org and the `0`/`1` cases are
  unreachable through the database — which is how a threshold of `> 0` would
  otherwise sit here unnoticed, passing every test that exists.
  """
  @spec gap?(non_neg_integer() | :unknown) :: boolean()
  def gap?(count) do
    strict_host?() != true and is_integer(count) and count > 1
  end

  @doc """
  Whether `TENANT_STRICT_HOST=false` is set on a deployment with more than one
  organization — a setting Kiln no longer honours there (#1662).

  Not a gap: routing refuses unknown hosts anyway (`strict_host?/0`). It is an
  operator who believes an unmatched host still reaches the default org, and
  whose load balancer, bare-IP check or forgotten alias is now getting `404`s.
  So the same three places that reported the #660 gap say this instead, as an
  error: boot, the second org's create, and `/editor/system`.
  """
  @spec strict_host_false_ignored?() :: boolean()
  def strict_host_false_ignored?, do: false_ignored?(org_count())

  @doc """
  The pure half of `strict_host_false_ignored?/0`, for the reason `gap?/1` gives.
  """
  @spec false_ignored?(non_neg_integer() | :unknown) :: boolean()
  def false_ignored?(count) do
    strict_host_setting() == false and is_integer(count) and count > 1
  end

  @doc """
  Whether the editor console shares an origin with more than one organization's
  public site (#1661): `KILN_CONSOLE_HOST` unset, and a second organization
  exists.

  An org admin's code injection (`head_html` / `footer_html`, #490) runs on
  that org's delivery pages. With the console on the same host, the snippet is
  same-origin with it and can `fetch("/editor/…", {credentials: "same-origin"})`
  as any editor who loads the site while signed in — a platform admin
  included, who is an admin on every org. On a single-org install the org admin
  and the operator are one party, so this only warns once a second exists.
  Accepted at 1.0 with this warning rather than forced (threat model, residual
  risk 16): see `docs/code-injection.md`.
  """
  @spec console_shares_origin?() :: boolean()
  def console_shares_origin?, do: console_shares_origin?(org_count())

  @doc """
  The pure half of `console_shares_origin?/0`, for the reason `gap?/1` gives.
  """
  @spec console_shares_origin?(non_neg_integer() | :unknown) :: boolean()
  def console_shares_origin?(count) do
    is_nil(KilnCMSWeb.Plugs.ConsoleHost.console_host()) and is_integer(count) and count > 1
  end

  @doc """
  Why the console refuses what a site's injected code must never do with a
  platform admin's session, or `nil` when it doesn't (threat model, residual
  16): `:console_shares_origin` while `KILN_CONSOLE_HOST` is unset and there
  is more than one organization, **or that can't be told**.

  What it refuses, each server-side when it is asked: every write a
  person's platform-admin power authorizes, except a closed list of
  power-reducing ones, and that power's reads of personal data
  (`KilnCMS.Accounts.ConsoleOrigin`, ADR 0093); a backup's download (#2225);
  adding, changing, testing, checking the host key of, trusting or adopting a
  directory on a backup destination; asking for a backup, a resume or a
  re-send as a person; and the instance security-log export. The scheduler,
  the step chain and the backup command line run as the `:backups` system
  actor and are never refused: none of them is a browser.

  Lazy, because a platform admin's every write asks it: a console host set
  answers nil with no query, a tracked verdict other than `:single` refuses
  with no query, and only a `:single` verdict (or tracking off) counts the
  organizations. Nothing is cached here: an allow must never be, and a
  refusal on a tracked node is already the `:multi` verdict.
  """
  @spec console_origin_refusal() :: :console_shares_origin | nil
  def console_origin_refusal, do: refusal_for(console_origin_refusal_reason())

  @doc """
  Which half of `console_origin_refusal/0` refuses, from the same reads:
  `:several_orgs` when there is known to be more than one organization,
  `:org_count_unknown` when that can't be told (the count can't be read, or
  this node hasn't counted yet), or `nil` when nothing is refused. For a
  page's wording only; `console_origin_refusal/0` is what decides.
  """
  @spec console_origin_refusal_reason() :: refusal_reason()
  def console_origin_refusal_reason do
    case refusal_console_host() do
      host when is_binary(host) ->
        nil

      nil ->
        case org_verdict() do
          :single -> console_origin_refusal_reason(nil, org_count(), :single)
          verdict -> console_origin_refusal_reason(nil, :unknown, verdict)
        end
    end
  end

  # The console host the refusal reads: the configured one, or, in the test
  # build only, one a test declared for its own process tree (below). The
  # routing path reads `ConsoleHost.console_host/0` alone, so the seam never
  # changes what a request is served.
  defp refusal_console_host,
    do: KilnCMSWeb.Plugs.ConsoleHost.console_host() || test_console_host()

  # The test seam (`config/test.exs`, `:console_origin_test_seam`): compiled into
  # the test build only, so a release has no way to switch the refusal off.
  # A test declares a console host for its own process and everything that
  # runs on its behalf (`$callers`: a LiveView, a Task, an inline Oban job),
  # without the VM-global `Application.put_env` that would also change routing
  # and leak into every concurrent test. With nothing declared it returns nil
  # and the refusal decides as in production: the test build refuses by
  # default and never fails open.
  if Application.compile_env(:kiln_cms, :console_origin_test_seam, false) do
    @test_console_host_key {__MODULE__, :console_origin_test_host}

    @doc false
    def console_origin_test_seam_key, do: @test_console_host_key

    defp test_console_host do
      Enum.find_value([self() | Process.get(:"$callers", [])], &declared_console_host/1)
    end

    defp declared_console_host(pid) when pid == self(), do: Process.get(@test_console_host_key)

    defp declared_console_host(pid) when is_pid(pid) and node(pid) == node() do
      case Process.info(pid, :dictionary) do
        {:dictionary, dictionary} ->
          case List.keyfind(dictionary, @test_console_host_key, 0) do
            {_key, host} -> host
            nil -> nil
          end

        nil ->
          nil
      end
    end

    defp declared_console_host(_other), do: nil
  else
    defp test_console_host, do: nil
  end

  @doc """
  The pure half of `console_origin_refusal/0`: from the console host (nil
  when unset), the organization count (`org_count/0`) and this node's
  `KilnCMSWeb.Tenant.OrgCount` verdict.

  Fails closed, unlike the boot warning `console_shares_origin?/1`: a count
  that can't be read (`:unknown`) refuses, and so does a verdict that isn't
  `:single` (a node that hasn't managed to count yet, or that heard of a
  second organization).
  """
  @spec console_origin_refusal(
          String.t() | nil,
          non_neg_integer() | :unknown,
          OrgCount.verdict()
        ) :: :console_shares_origin | nil
  def console_origin_refusal(console_host, count, verdict),
    do: refusal_for(console_origin_refusal_reason(console_host, count, verdict))

  @typedoc "Why `console_origin_refusal/0` refuses, or nil (`console_origin_refusal_reason/0`)."
  @type refusal_reason :: :several_orgs | :org_count_unknown | nil

  @doc """
  The pure half of `console_origin_refusal_reason/0`, deciding exactly as
  `console_origin_refusal/3` does: anything but a console host, or a
  `:single` verdict with a count of at most one, refuses. A known count above
  one or a `:multi` verdict is `:several_orgs`; everything else that refuses
  is `:org_count_unknown`.
  """
  @spec console_origin_refusal_reason(
          String.t() | nil,
          non_neg_integer() | :unknown,
          OrgCount.verdict()
        ) :: refusal_reason()
  def console_origin_refusal_reason(console_host, _count, _verdict) when is_binary(console_host),
    do: nil

  def console_origin_refusal_reason(nil, count, :single) when is_integer(count) and count <= 1,
    do: nil

  def console_origin_refusal_reason(nil, count, :single) when is_integer(count),
    do: :several_orgs

  def console_origin_refusal_reason(nil, _count, :multi), do: :several_orgs
  def console_origin_refusal_reason(nil, _count, _verdict), do: :org_count_unknown

  defp refusal_for(nil), do: nil
  defp refusal_for(_reason), do: :console_shares_origin

  # The verdict is only evidence where this node keeps it. `config/test.exs`
  # switches the tracking off, so nothing ever counts and it stays `:unknown`
  # (`OrgCount`'s "Tests"); the count read just now decides alone there.
  defp org_verdict, do: if(OrgCount.tracking?(), do: OrgCount.verdict(), else: :single)

  @doc """
  The operator message for `strict_host_false_ignored?/0` — one wording for the
  boot report and the org-create log, so the two cannot drift.
  """
  @spec strict_host_false_ignored_message() :: String.t()
  def strict_host_false_ignored_message do
    "TENANT_STRICT_HOST=false is set, but this deployment has more than one " <>
      "organization, and Kiln no longer honours false there (#1662): a request " <>
      "whose Host matches no organization is REFUSED (404, or 503 while the " <>
      "database is unreachable) instead of being served the default org's site. " <>
      "Give every host that should reach a site to an organization (a subdomain " <>
      "of TENANT_BASE_HOST or a custom_domain — the default org included), or " <>
      "redirect it to one at your proxy; the " <>
      "PHX_HOST apex, KILN_CONSOLE_HOST, the health probes and the payment " <>
      "webhook are never refused. Then remove TENANT_STRICT_HOST=false; see " <>
      "docs/multi-tenancy.md."
  end

  @doc """
  The operator message for `console_shares_origin?/0`, shared by the boot report
  and the org-create log.
  """
  @spec console_shares_origin_message() :: String.t()
  def console_shares_origin_message do
    "KILN_CONSOLE_HOST is unset on a deployment with more than one organization, " <>
      "so the editor console is served on every organization's own host. An org " <>
      "admin's code injection (head/footer HTML) is then same-origin with the " <>
      "console and can act with the session of any editor who opens that site " <>
      "while signed in — a platform admin included (#1661). Set " <>
      "KILN_CONSOLE_HOST to a host no organization controls, under PHX_HOST " <>
      "(e.g. console.<PHX_HOST>), and point it and *.<that host> at Kiln in DNS " <>
      "and TLS: each organization's console then gets its own origin, " <>
      "<slug>.<console host> (#1688). Or grant org admin only to people you " <>
      "would trust with the console. See docs/code-injection.md."
  end

  @doc """
  How many organizations exist, or `:unknown` if the question cannot be answered.

  Total by construction. One caller renders a page, one runs after an
  organization's create, and one runs during boot — a count that raised in any of
  them would turn an advisory into a worse failure than the one it describes. A
  database that is not up yet is not evidence of a misconfiguration.

  "Cannot be answered" means raised **or exited** (#1288). It was a bare
  `rescue` here, which covers a refused connection but not a `:gen_server.call`
  into a pool process that is not alive — so the boot check this exists for
  could still take the boot down. `KilnCMS.Config.Report.probe/2` owns that
  distinction for both readers of this shape.
  """
  @spec org_count() :: non_neg_integer() | :unknown
  def org_count do
    KilnCMS.Config.Report.probe(:unknown, fn ->
      # authorize?: false — boot/config advisory, no actor; a bare count leaks
      # nothing per-org.
      case Ash.count(KilnCMS.Accounts.Organization, authorize?: false) do
        {:ok, n} -> n
        _error -> :unknown
      end
    end)
  end

  @doc """
  Resolve the organization for a request host.

  Three outcomes, and the third is the one to read carefully:

    * `{:ok, org}` — the host matches an org (subdomain, custom domain, or the
      canonical base host), or it matches none and the lenient fallback applies.
    * `:error` — the host names **no org** and `strict_host?/0` is on.
    * `:unavailable` — the lookup could not be *performed* (Postgres down) for a
      host strict matching would refuse.

  Both of the last two refuse the request, but they answer different questions,
  and a caller that collapses them tells the client a lie — "no such host"
  about a host that may well exist. See `UnavailableError` and
  `KilnCMSWeb.Plugs.SetTenant`, which answers the second with a retryable 503.

  ## A failed read is not a miss (#1124, #341)

  #1124 gave the lookups below an `:error` distinct from `nil`, so a transient
  blip could not be *cached* as "no such org" for the negative TTL. What it did
  not settle is what an uncached failed read should mean, and the behavior it
  inherited — refuse — is wrong wherever nothing is meant to be refused:

    * **Strict matching off** (the default, and the whole single-host install):
      a failed read now falls back to the default org, exactly as a miss does.
      That path refuses nothing by construction, so refusing on an
      infrastructure failure was a behavior no configuration asked for — and
      since `SetTenant` halts in the endpoint, above the router, the request was
      refused *before* reaching the content cache #341 exists to serve it from.
      Once a host's `KilnCMS.Cache.Hosts` entry aged out mid-outage, every
      request on it got "this server does not serve the requested host". This is
      also what the code did *before* #1124, when every lookup collapsed a
      failed read to `nil` — the docstring's promise about the apex was written
      against that version and had quietly stopped being true.

    * **Strict matching on**, off the canonical host: falling back would serve
      the default org's content and branding on an unrecognized host, which is
      the leak #563 exists to prevent — so the request is still refused, as
      `:unavailable` rather than as `:error`.

  The canonical base host is never refused either way. The deployment must
  always answer on its own name, and serving the default org there is what
  strict matching does for that host anyway, so the apex costs nothing to keep
  up: `default_org/0` degrades to an id-only struct, which is all a
  cache-served request needs.

  Callers that can reject the request should use this; `resolve_org/1` is the
  never-failing form for those that cannot.
  """
  @spec fetch_org(String.t() | nil) :: {:ok, Accounts.Organization.t()} | :error | :unavailable
  def fetch_org(host) do
    case known_org(host) do
      %Accounts.Organization{} = org -> {:ok, org}
      :error -> if refused?(host), do: :unavailable, else: {:ok, default_org()}
      nil -> if refused?(host), do: :error, else: {:ok, default_org()}
    end
  end

  # Whether strict matching refuses this host at all. Deliberately one predicate
  # across both unresolved cases: *which* hosts are refused is a policy question
  # with a single answer, and only what the caller is told about the refusal
  # depends on why the lookup came back empty. The bare console host (#740) is
  # the default org's console and is never refused, strict or not — the same
  # standing the canonical apex has. An org's console host (`<slug>.<console
  # host>`, #1688) is not exempt: one whose slug names no org is refused under
  # strict matching like any other unknown host.
  defp refused?(host),
    do: strict_host?() and not canonical_host?(host) and not console_host?(host)

  # `KILN_CONSOLE_HOST`, when set — see `KilnCMSWeb.Plugs.ConsoleHost`.
  defp console_host?(host) when is_binary(host) do
    case KilnCMSWeb.Plugs.ConsoleHost.console_host() do
      nil -> false
      console -> normalize(host) == console
    end
  end

  defp console_host?(_host), do: false

  @doc """
  Whether `host` is one this deployment serves as itself: the canonical base
  host, the console host, a site's subdomain, custom domain or console host
  (`<slug>.<console host>`). Never the lenient fallback — an unknown host that
  `fetch_org/1` would answer with the default org is not one of ours here.

  For a question asked about a host the *request* did not arrive on, such as
  the hostname a human-verification provider reports a token was solved on
  (`KilnCMS.Challenge.Gate`, #2249). Read through the same host cache as
  `fetch_org/1`, so it costs a cache lookup.
  """
  @spec deployment_host?(String.t() | nil) :: boolean()
  def deployment_host?(host) when is_binary(host) do
    canonical_host?(host) or console_host?(host) or
      match?(%Accounts.Organization{}, known_org(host))
  end

  def deployment_host?(_host), do: false

  @doc """
  Whether `host` is one of the site `org_id`'s own: its custom domain, its
  subdomain, its console host, and for the default org the base and console
  hosts. Never the lenient fallback, as in `deployment_host?/1`, which asks the
  same of any site.

  Raises when the host could not be looked up: "no" would be a guess, and the
  caller holds an entry as sent from a stranger's page on it.

  For a site's own human-verification keys (#2505), which vouch only for a
  check solved on that site.
  """
  @spec serves_org?(String.t() | nil, Ash.UUID.t()) :: boolean()
  def serves_org?(host, org_id) when is_binary(host) and is_binary(org_id) do
    case known_org(host) do
      %Accounts.Organization{id: ^org_id} -> true
      :error -> raise "the site this host belongs to could not be looked up"
      _another_or_none -> false
    end
  end

  def serves_org?(_host, _org_id), do: false

  @doc """
  The hosts `org` answers on, for showing to its admin: those of
  `host_cache_keys/1` that resolve to it.
  """
  @spec org_hosts(Accounts.Organization.t()) :: [String.t()]
  def org_hosts(%Accounts.Organization{} = org),
    do:
      org |> host_cache_keys() |> Enum.filter(&match?(%{id: id} when id == org.id, known_org(&1)))

  @doc """
  `fetch_org/1` for a socket's connect info, whose host lives at `[:uri, :host]`.

  Sockets bypass the plug pipeline, so each one has to resolve its own tenant,
  and all three did it by hand-writing the same `get_in/2` — three copies of one
  accessor, and of the reasoning about what an absent host means. A missing host
  (no `connect_info`, as in a bare test connect) resolves to the default org, or
  is refused under `TENANT_STRICT_HOST` (#563), exactly as a request whose
  `Host` matches nothing would be — `:unavailable` included, which a socket
  refuses like `:error` for want of anything better to send over a transport
  that has no 503.
  """
  @spec fetch_org_from_connect_info(map()) ::
          {:ok, Accounts.Organization.t()} | :error | :unavailable
  def fetch_org_from_connect_info(connect_info) do
    fetch_org(connect_info_host(connect_info))
  end

  @doc """
  The host a socket's connect info names, or `nil` — the same value
  `fetch_org_from_connect_info/1` resolves against, exposed so a caller that
  needs the host too (a refused-connect alert, #678) doesn't hand-write a
  fourth copy of this `get_in/2`.
  """
  @spec connect_info_host(map()) :: String.t() | nil
  def connect_info_host(connect_info), do: get_in(connect_info, [:uri, Access.key(:host)])

  defp canonical_host?(host) when is_binary(host), do: normalize(host) == base_host()
  defp canonical_host?(_), do: false

  @doc """
  Resolve the organization for a request host, always returning an org struct
  (falls back to the default org even under `strict_host?/0`), so callers never
  have to handle `nil`.
  """
  @spec resolve_org(String.t() | nil) :: Accounts.Organization.t()
  def resolve_org(host) do
    case known_org(host) do
      %Accounts.Organization{} = org -> org
      _ -> default_org()
    end
  end

  # The default org is exactly what the canonical base host resolves to, so the
  # fallback reads through that host's `KilnCMS.Cache.Hosts` entry instead of
  # the database. It used to call `Accounts.default_org/0` directly, which made
  # every request on a host that resolves to nothing — a health check by IP, a
  # platform's internal hostname when `PHX_HOST` is a custom domain, any
  # unrecognised `Host` with strict matching off — cost an `organizations` read
  # in the endpoint, above every rate limiter, even though that host's own miss
  # was cached. Under load that read queued on the pool behind delivery's
  # writes and was most of the endpoint's latency.
  #
  # One entry, not a second one beside it: the fallback and the apex are the
  # same resolution, so they share its TTL and whatever invalidates it, and
  # cannot disagree about which default org they are serving.
  #
  # The seed row can miss on a broken/uninitialized install, so a synthetic
  # default-id-only struct is the final fallback rather than propagating a `nil`
  # for callers to crash on. A failed read (`:error`) lands there too, uncached
  # — `resolve_known/1` passes it through and `Cache.Hosts` never stores it —
  # so it is neither remembered nor treated as “no such org”.
  defp default_org do
    case resolve_cached(base_host()) do
      %Accounts.Organization{} = org -> org
      _ -> %Accounts.Organization{id: Accounts.default_org_id()}
    end
  end

  # The org this host names, or `nil` if it names none.
  #
  # Both outcomes are cached, in `KilnCMS.Cache.Hosts` — a cache of its own, not
  # the content one. That separation is what makes caching a miss safe: a flood
  # of distinct attacker Host headers under `*.<base>` evicts only other host
  # entries, never hot published pages (#659). Before it, `nil` was deliberately
  # never committed, so every unknown host cost a database round trip for ever,
  # unmetered — tenant refusal halts in the endpoint above every rate limiter
  # (#336 review, resolution-cache DoS). See that module for the TTLs and for
  # what a negative entry does and does not cost.
  defp known_org(host) when is_binary(host) do
    case normalize(host) do
      "" -> nil
      host -> resolve_cached(host)
    end
  end

  defp known_org(_), do: nil

  # Hostnames are case-insensitive (RFC 3986) and `socket.host_uri`/`conn.host`
  # aren't normalized, so downcase before matching/caching — otherwise
  # `Acme.Example.com` fails the suffix/slug match and mis-resolves to the
  # default org, and case variants fragment the cache (#336 review).
  #
  # The trailing dot of a rooted FQDN goes too. `acme.example.com.` is what a
  # browser sends when the user types the rooted form, and it names exactly the
  # same host — but it fails every suffix and equality test below, so without
  # this it resolves to the default org (before #563) or 404s the tenant on
  # their own domain (after).
  defp normalize(host), do: host |> String.trim_trailing(".") |> String.downcase()

  defp resolve_cached(host) do
    KilnCMS.Cache.Hosts.fetch(host, fn -> resolve_known(host) end)
  end

  # A real org (by subdomain slug or custom domain), or the default org when the
  # host IS the canonical base host. `nil` for anything else — which `Cache.Hosts`
  # stores as its own `:unresolved` sentinel, because Cachex uses `nil` for "not
  # present" and a cached miss has to be distinguishable from never having asked.
  #
  # This function is the only thing that writes a negative entry, and it
  # distinguishes a genuine miss (`nil`) from a failed read (`:error`) — the
  # latter is passed through uncached so a transient DB blip is not remembered
  # as "no such org" for the negative TTL (#1124). `Cache.Hosts` only caches
  # `:unresolved` for a true `nil`, never for `:error`.
  #
  # Not caching it was only half the fix: what the uncached `:error` then *means*
  # is `fetch_org/1`'s call, and until it was made the blip still refused the
  # request outright. See that function.
  #
  # Console hosts (#1688) are matched first: the bare console host is the
  # default org's, as the apex is, and `<slug>.<console host>` is that org's
  # console. First, because the console host is usually itself a subdomain of
  # the base host, and would otherwise resolve as the org whose slug is its
  # first label (`console`).
  defp resolve_known(host) do
    console_label = KilnCMSWeb.Plugs.ConsoleHost.org_label(host)

    cond do
      host == base_host() or host == KilnCMSWeb.Plugs.ConsoleHost.console_host() ->
        resolve_default()

      is_binary(console_label) ->
        lookup(:slug, console_label)

      true ->
        resolve_site_host(host)
    end
  end

  defp resolve_default do
    case read_degrading_exit(&Accounts.default_org/0) do
      %Accounts.Organization{} = org -> org
      nil -> nil
      :error -> :error
    end
  end

  defp resolve_site_host(host) do
    case by_subdomain(host) do
      %Accounts.Organization{} = org ->
        org

      :error ->
        :error

      _ ->
        case by_custom_domain(host) do
          %Accounts.Organization{} = org -> org
          :error -> :error
          _ -> nil
        end
    end
  end

  # A subdomain of the base host resolves by org slug. The bare base host (no
  # subdomain) and any host not under the base fall through to custom-domain /
  # default resolution.
  defp by_subdomain(host) do
    base = base_host()
    suffix = "." <> base

    if host != base and String.ends_with?(host, suffix) do
      slug = String.replace_suffix(host, suffix, "")
      # A multi-label prefix (`a.b.example.com`) isn't a tenant slug.
      if slug != "" and not String.contains?(slug, "."), do: lookup(:slug, slug)
    end
  end

  defp by_custom_domain(host), do: lookup(:custom_domain, host)

  # Both lookups bypass the policies: host→tenant resolution runs before any
  # actor exists (it is what the router scopes every later read by), and the
  # `Organization` read policy — admin-or-member — would deny every anonymous
  # request. The host is the only input, and only a resolved org id/struct
  # leaves here.
  defp lookup(:slug, value) do
    read_degrading_exit(fn ->
      # authorize?: false — pre-auth host→tenant resolution: no actor exists yet.
      case Accounts.get_organization_by_slug(value, authorize?: false) do
        {:ok, %Accounts.Organization{} = org} -> org
        {:ok, nil} -> nil
        {:error, error} -> if not_found?(error), do: nil, else: :error
        _ -> :error
      end
    end)
  end

  defp lookup(:custom_domain, value) do
    read_degrading_exit(fn ->
      # authorize?: false — pre-auth host→tenant resolution: no actor exists yet.
      case Accounts.get_organization_by_domain(value, authorize?: false) do
        {:ok, %Accounts.Organization{} = org} -> org
        {:ok, nil} -> nil
        {:error, error} -> if not_found?(error), do: nil, else: :error
        _ -> :error
      end
    end)
  end

  # The exit half of "a failed read is not a miss" (#1335, the shape #1288
  # named): a refused connection or a queue timeout RAISES, which Ash wraps
  # into the `{:error, _}` the clauses above already judge — but a read into a
  # pool process that is not alive (crashed, or restarting under its
  # supervisor) EXITS, and an exit sails past every branch to crash whatever
  # asked for the tenant: `SetTenant` for a request, `on_mount` for a LiveView.
  #
  # `:error` is not a shrug here — it is `fetch_org/1`'s designed answer for
  # "the lookup could not be performed" (#341/#1124): strict hosts get a
  # retryable `:unavailable`, lenient installs degrade to the default org.
  # That considered fail-direction is why this does NOT reach for
  # `Config.Report.probe/2`, whose own docstring scopes it to advisory-only
  # reads. `:exit` only, no `rescue` or `:throw`: a raise this deep is either
  # already `{:error, _}` by the time Ash returns it or a bug that should
  # fail loudly, and a throw out of a database read is always the latter.
  #
  # Public (`@doc false`) for the same reason `probe/2`'s guard is tested
  # where it lives: the exit clause can only be forced deterministically by
  # calling this directly.
  @doc false
  @spec read_degrading_exit((-> result)) :: result | :error when result: term()
  def read_degrading_exit(fun) do
    fun.()
  catch
    :exit, _reason -> :error
  end

  # Ash wraps a get_by miss in an `Invalid`/`Query` envelope whose `errors`
  # list carries the real class, so this recurses rather than matching the
  # top-level struct (same pattern as `Firing.References.not_found?/1`).
  defp not_found?(%Ash.Error.Query.NotFound{}), do: true
  defp not_found?(%{errors: errors}) when is_list(errors), do: Enum.any?(errors, &not_found?/1)
  defp not_found?(_other), do: false

  @doc """
  The base host subdomains are carved from. Defaults to the endpoint's canonical
  `url[:host]` (i.e. `PHX_HOST`); override with `config :kiln_cms, :tenant_base_host`.

  Normalized the same way an incoming host is, because it is compared against
  one. `runtime.exs` strips a scheme and trailing slash off `PHX_HOST` but not
  case, so `PHX_HOST=Example.com` would otherwise match no host at all: with
  strict matching off that is invisible (everything lands on the default org),
  and with it on the apex and every tenant subdomain 404.
  """
  @spec base_host() :: String.t()
  def base_host do
    (Application.get_env(:kiln_cms, :tenant_base_host) ||
       get_in(Application.get_env(:kiln_cms, KilnCMSWeb.Endpoint, []), [:url, :host]) ||
       "localhost")
    |> normalize()
  end
end
