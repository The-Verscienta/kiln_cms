defmodule KilnCMS.Security.ScannerGuard do
  @moduledoc """
  Smart 404 blocking (#2253): an address that racks up delivery 404s inside a
  window, or probes "bait" paths no site of ours serves, gets a temporary
  `KilnCMS.CMS.IpBlockRule` (#2242) and a `:ip_auto_blocked` security event
  (#2241).

  **Off by default** (`config :kiln_cms, :scanner_blocking, enabled: false`;
  `KILN_SCANNER_BLOCKING=1` turns it on). With it off, `record_miss/2` returns
  before reading anything and no counter row is written.

  ## Where it is called

  From `KilnCMSWeb.ContentController`'s `not_found/2`, after the alias table,
  the redirect table and the paywall teaser have all missed, so a redirect-
  managed path never counts. Only that funnel: API, media and static 404s are
  not counted, and neither is a non-`GET`/`HEAD` request (the `unlock` POST).

  ## What counts

  Every miss charges `threshold` per `window_ms` (default 60 per 10 minutes) for
  the address; a miss on a bait path (`bait_paths`, matched on the normalized,
  case-folded path, exactly or as a directory prefix) also charges the stricter
  `bait_threshold` (default 5). The window is a *fixed*, epoch-aligned window
  (`KilnCMS.Accounts.ThrottleStore`), not a sliding one: a burst straddling a
  boundary is split across two windows. Counters live in the shared throttle
  table, so they hold across nodes and need no memory of their own.

  IPv6 clients are counted and blocked as their `/64`: a host rotates through
  its whole prefix for free. IPv4 is `/32`.

  ## What never counts (false-positive guards)

    * the guard is off; or the request is not `GET`/`HEAD`; or the site is unknown
    * a signed-in visitor
    * loopback, private (RFC 1918), unique-local, link-local and CGNAT
      (`100.64.0.0/10`) addresses, unspecified, multicast and reserved ones
      (anything `Cidr.public_unicast?/1` refuses), and any `TRUSTED_PROXIES`
      range: those are a proxy, a health check or a whole office behind one
      NAT, never one scanner
    * a request carrying a forwarding header that no trusted proxy vouches for
      (`Plugs.ClientIp.untrusted_forwarding?/1`): `remote_ip` is then the
      proxy's, and blocking it would block the site. Any client can send such
      a header, so where clients connect to Kiln directly the operator sets
      `TRUSTED_PROXIES=none`: the request is then counted against the address
      that connected. Until then the IP block page says that these requests
      are skipped (`Plugs.ClientIp.unvouched_forwarding/0`)
    * an address the block list already matches
    * a search-engine claim (`KilnCMS.BotClass.search_engine/1`: Googlebot,
      bingbot, ...) is exempt from the miss threshold only, and only until
      `KilnCMS.CrawlerVerification` proves it false (#2254). A verified claim
      keeps the exemption, always. A claim whose address fails the
      reverse-DNS check counts like any other client. A DuckDuckBot claim
      from an address outside DuckDuckGo's fresh published list (#2586) is
      evidence, not a proof, since a list can lag a vendor's new crawler
      (#2852): it counts once the list has had a day to name it and still
      does not (`CrawlerVerification.listing_overdue?/3`: the counted client
      is still outside a list fetched 24 hours or more after the instance
      first saw it miss), or in a marked IPv6 `/64`, and keeps the exemption until
      then. A claim whose PTR query
      got no answer (a timeout, SERVFAIL) keeps it only while this node's
      resolver is itself failing (`CrawlerVerification.resolver_failing?/1`,
      #2588): while other lookups get answers, the silence is the address's
      own reverse zone, which a scanner can choose, and its misses count. A
      claim whose PTR named one of the engine's documented crawl hosts
      (`*.spider.yandex.com`, `*.crawl.baidu.com`, `*.crawl.baidu.jp`,
      `fulltextrobot-*.seznam.cz`, see `CrawlerVerification.Engines`) and
      whose forward query for that host got no answer, with its full time
      budget, keeps it: that silence is the engine's own zone
      (`CrawlerVerification.crawl_host_silence/3`).
      A forward query left unanswered for any other name under the engine's
      domain is read like an unanswered PTR query (#3451): anyone can be
      delegated such a name and leave it lame. Its answered PTR query counts
      as the resolver answering, so it is counted for at least the health
      window after its lookup (#2840). A claim not proven
      either way (a lookup pending or skipped, a resolver error while the
      resolver is failing) keeps it unless the address's IPv6 `/64` is marked
      (`CrawlerVerification.network_flagged?/2`, #2838): another address in
      it recently failed its own lookup, or went silent while the resolver
      answered. The guard counts a `/64` as one client, so a scanner rotating
      through it would otherwise never meet its own failures. IPv4 has no
      mark: it is counted per address, which its own verdict covers. A claim
      nothing can check (DuckDuckBot with no fresh list, ranges turned off, or
      a list holding no range for the address's family, which is every IPv6
      claim) goes to the claim tally below: from an unmarked IPv6 `/64`
      (#3450), and from an IPv4 address, tallied per address (#3503). With
      verification off (`KILN_CRAWLER_VERIFICATION=false`) the engine's name
      in the user agent is enough. Link-preview fetchers (facebookexternalhit,
      Twitterbot, LinkedInBot) and Slurp are not exempt. **Bait paths count
      for everyone**: no crawler has a reason to ask for one. A bait hit
      from another site's page is read as an ordinary browser-signed miss
      (see "Browser-signed misses" below).

  A request carrying browser Fetch Metadata is not on this list: its
  ordinary misses get a bounded allowance, then count.

  ## Browser-signed misses

  A request is *browser-signed* when it carries `Sec-Fetch-Mode` or
  `Sec-Fetch-Dest`, or a `Sec-Fetch-Site` other than `none`/`same-origin`.
  These headers are a client claim: any script can
  send them, with any value, so they never decide whether a miss counts.
  They only size an allowance.

    * A bait hit counts. One whose `Sec-Fetch-Site` is `cross-site` or
      `same-site` came from another site's page, so it is charged as an
      ordinary browser-signed miss (next point) rather than to the bait
      counter. Every other bait hit, with `Sec-Fetch-Mode` or
      `Sec-Fetch-Dest` or none of them, charges the bait counter. A recent
      sign-in from the address prevents the block (below).
    * An ordinary miss from a browser-signed request that names no search
      engine is charged to the same allowance as the claim tally below,
      with the same client key, `threshold` and `window_ms`. While the
      allowance holds, the miss is exempt; past it, the miss also charges the
      ordinary miss counter. A client sending only browser-signed misses
      trips on miss `2 × threshold + 1` of a window. The allowance absorbs a
      page's stale links and broken same-origin images.
    * A search-engine claim keeps its own rules: a verified claim stays
      exempt, a claim proven false counts from its first miss with no
      allowance, and a claim nothing can check is tallied. The allowance is
      one per client: alternating a crawler claim and browser headers does
      not earn two.

  ## The claim tally (#3450)

  A DuckDuckBot claim can be checked against nothing when DNS has no domain
  for it and its published list cannot answer: the list was never fetched,
  is stale, is turned off (`KILN_CRAWLER_RANGES=false`), or holds no range
  for the address's family (no IPv6 range at all). So the guard's own
  observations are the evidence. Each such miss is first charged to the
  client's allowance (bucket `scanner_404_claim`, shared with browser-signed
  misses, the same client key,
  `threshold` and `window_ms` as the miss counter), so an IPv6 client is
  tallied as its `/64` (#3450) and an IPv4 client per address, a mapped
  IPv4 address with it (#3503). A claim from a marked IPv6 `/64` skips the
  tally and counts. While the tally allows, the miss is exempt. Once the
  tally is past `threshold` in the window, the miss **also** charges the
  ordinary miss counter, and trips it like any other miss, with the reason
  `miss_threshold`. So the claims a client makes count toward the miss
  threshold once the client has made `threshold` of them in the window: a
  client making only such claims trips on miss `2 × threshold + 1` of a
  window. One that mixes them with counted misses trips once its counted
  misses pass `threshold`: the first `threshold` claims of a window are
  exempt, and once the tally is full each further claim adds one to the
  counted misses. No setting of its own.

  At the moment of the trip the block is also skipped when the address has a
  successful `:sign_in` event on this site in the last 24 hours (one indexed
  read): a person behind a shared address who can sign in is not a scanner.

  ## The block

  One rule per address, `block_ms` long (default 60 minutes), with the fixed
  note "Automatic: scanner 404s", created as the `:scanner_guard`
  system actor, which the `IpBlockRule` policy admits to `:create` and nothing
  else. A false positive heals itself when the rule expires, or an admin deletes
  it in the console. The trip is claimed once per block window
  (`ThrottleStore.hit/5` with a limit of 1), so a flood from one address writes
  one rule and one event, not thousands. Automatic rules are capped per org
  (`max_auto_rules/0`); at the cap a new trip is logged and skipped rather than
  evicting a rule, because the guard may not delete (see the policy).

  ## Off the request path, failing open

  The counting and the write run in a supervised task like
  `KilnCMSWeb.MissedPathTracking`. A saturated supervisor drops the count (the
  guard fails open), a database fault is swallowed and logged without an
  address, and the 404 renders either way. Under test (`:async_analytics`
  false) the work runs inline.

  The `:ip_auto_blocked` event carries only `reason`, `count` (the threshold
  that was crossed), `window_minutes` and `block_minutes`, plus
  `fetch_metadata: true` when the request that tripped it was browser-signed
  (a client claim, recorded to tell a likely lure from a plain scanner, never
  proof of either). The path is attacker-controlled and is never recorded;
  the address is the event's `ip`.
  """

  require Ash.Query
  require Logger

  alias KilnCMS.Accounts.ThrottleStore
  alias KilnCMS.BotClass
  alias KilnCMS.CMS
  alias KilnCMS.CrawlerVerification
  alias KilnCMS.Security
  alias KilnCMS.Security.Cidr
  alias KilnCMS.Security.IpBlocklist
  alias KilnCMS.Security.Recorder
  alias KilnCMS.SystemActor
  alias KilnCMSWeb.Plugs.ClientIp

  @miss_bucket "scanner_404"
  @bait_bucket "scanner_bait"
  @trip_bucket "scanner_trip"
  # One allowance per client, charged by crawler claims nothing can check and
  # by browser-signed misses alike, so the two never stack. The name predates
  # the browser half.
  @allowance_bucket "scanner_404_claim"

  @note "Automatic: scanner 404s"

  @recent_sign_in_hours 24

  # The search engines whose name in a user agent exempts a request from the
  # miss threshold while crawler verification is off. With it on, the claim is
  # read by `BotClass.search_engine/1` and checked instead (`claim_policy/2`).
  @search_bots ~w(googlebot storebot-google bingbot duckduckbot applebot yandexbot baiduspider
                   seznambot mojeekbot)

  @defaults [
    enabled: false,
    threshold: 60,
    window_ms: :timer.minutes(10),
    block_ms: :timer.minutes(60),
    bait_threshold: 5,
    # Automatic rules the guard may hold at once per org. A scanner spread over
    # hundreds of addresses cannot grow the list (and the matcher's cache)
    # without bound.
    max_auto_rules: 300,
    bait_paths: ~w(
      /wp-login.php /xmlrpc.php /wp-admin /.env /.git /.aws /.ssh
      /phpmyadmin /pma /cgi-bin /actuator /boaform /server-status /vendor/phpunit
      /admin.php /config.php /shell.php /eval-stdin.php
    )
  ]

  @doc "The effective settings: compiled defaults, then `config :kiln_cms, :scanner_blocking`."
  @spec config() :: keyword()
  def config, do: Keyword.merge(@defaults, Application.get_env(:kiln_cms, :scanner_blocking, []))

  @doc "Is the guard on? Off unless an operator turned it on."
  @spec enabled?() :: boolean()
  def enabled?, do: Keyword.fetch!(config(), :enabled) == true

  @doc "Most automatic rules one org may hold at once."
  @spec max_auto_rules() :: pos_integer()
  def max_auto_rules, do: Keyword.fetch!(config(), :max_auto_rules)

  @doc "The note every automatic rule carries."
  @spec note() :: String.t()
  def note, do: @note

  @doc """
  Count a delivery 404 for `path` (the string `Redirects.resolve/3` was asked
  for) on `conn`, blocking the address if it trips a threshold.

  Always returns `:ok` and never raises: it is called on the way to rendering a
  404.
  """
  @spec record_miss(Plug.Conn.t(), String.t()) :: :ok
  def record_miss(%Plug.Conn{} = conn, path) when is_binary(path) do
    if enabled?() do
      case context(conn, path) do
        {:ok, ctx} -> dispatch(ctx)
        :skip -> :ok
      end
    end

    :ok
  rescue
    # A real boundary: the caller is rendering a 404 and nothing here may
    # change that. The failure is logged without the address or path.
    _error ->
      Logger.warning("ScannerGuard: could not evaluate a 404; failing open")
      :ok
  catch
    :exit, _reason -> :ok
  end

  def record_miss(_conn, _path), do: :ok

  # ---- the pure, in-request part --------------------------------------------

  defp context(conn, path) do
    with true <- conn.method in ["GET", "HEAD"],
         %{id: org_id} <- conn.assigns[:current_org],
         nil <- conn.assigns[:current_user],
         ip when is_tuple(ip) <- ClientIp.access_ip(conn),
         true <- Cidr.public_unicast?(ip),
         false <- trusted_proxy?(ip),
         false <- ClientIp.untrusted_forwarding?(conn),
         {:ok, cidr} <- block_cidr(ip) do
      browser_signed? = browser_signed?(conn)

      {:ok,
       %{
         org_id: org_id,
         ip: ip,
         cidr: cidr,
         key: "#{org_id}|#{cidr}",
         bait?: bait?(path) and not from_another_site?(conn),
         claim: miss_policy(claim_policy(conn, ip), browser_signed?),
         fetch_metadata?: browser_signed?,
         request: Recorder.request_context(conn)
       }}
    else
      _skip -> :skip
    end
  end

  defp trusted_proxy?(ip) do
    :kiln_cms
    |> Application.get_env(:trusted_proxies, [])
    |> Enum.any?(&Cidr.contains?(to_string(&1), ip))
  end

  # Browser Fetch Metadata. A client claim: any script can send these headers
  # with any value. It sizes an allowance for ordinary misses and is recorded
  # on the event; it never exempts a bait hit.
  defp browser_signed?(conn) do
    present? = fn name -> Plug.Conn.get_req_header(conn, name) != [] end

    present?.("sec-fetch-mode") or present?.("sec-fetch-dest") or cross_site?(conn)
  end

  # `Sec-Fetch-Site` names another site as the request's initiator. A bait hit
  # from one is charged as an ordinary browser-signed miss, not as bait.
  defp from_another_site?(conn) do
    case Plug.Conn.get_req_header(conn, "sec-fetch-site") do
      [] -> false
      [site | _] -> String.downcase(site) in ["cross-site", "same-site"]
    end
  end

  defp cross_site?(conn) do
    case Plug.Conn.get_req_header(conn, "sec-fetch-site") do
      [] -> false
      [site | _] -> String.downcase(site) not in ["none", "same-origin"]
    end
  end

  # What a miss from this request is charged to: `:exempt` (nothing),
  # `:counted` (the miss counter) or `:tallied` (the client's allowance first,
  # see the moduledoc). A request that names no search engine gets the
  # allowance only when it is browser-signed. A search-engine claim keeps its
  # own verdict, so a claim proven false gets no allowance for its headers.
  defp miss_policy(:no_claim, true = _browser_signed?), do: :tallied
  defp miss_policy(:no_claim, false = _browser_signed?), do: :counted
  defp miss_policy(policy, _browser_signed?), do: policy

  # The search-engine claim's verdict, or `:no_claim` when the user agent
  # names no search engine. `context/2` has already turned away untrusted
  # forwarding and non-public addresses, so the check sees the client's own
  # address. With verification off, the name in the user agent is enough, as
  # before.
  defp claim_policy(conn, ip) do
    ua = conn |> Plug.Conn.get_req_header("user-agent") |> List.first("")

    if CrawlerVerification.enabled?() do
      case BotClass.search_engine(ua) do
        nil -> :no_claim
        engine -> policy(CrawlerVerification.check(engine, ip), ip, engine)
      end
    else
      lowered = String.downcase(ua)
      if Enum.any?(@search_bots, &String.contains?(lowered, &1)), do: :exempt, else: :no_claim
    end
  end

  # A verified claim is exempt, always; a mark is never read against it. DNS
  # proving the claim false counts. A forward query that got no answer, with
  # its full time budget, for one of the engine's documented crawl hosts is
  # silence in the engine's zone, which a scanner cannot cause from its own
  # reverse zone, so it keeps the exemption and no mark takes it away (one a
  # slow PTR answer starved is `:error`). Any other name under the engine's
  # suffix can be delegated to anyone and left lame (#3451), so its silence
  # is read like an unanswered PTR query: exempt only while the resolver
  # itself is failing (#2588) and the /64 is not marked. The lookup's own PTR
  # answer reads as a working resolver for the health window after it (#2840).
  # A claim nothing has
  # proven either way loses it in a marked /64 (#2838).
  defp policy(:verified, _ip, _engine), do: :exempt
  defp policy(:disabled, _ip, _engine), do: :exempt
  defp policy({:unverified, :failed}, _ip, _engine), do: :counted

  defp policy({:unverified, :forward_error}, ip, engine) do
    case CrawlerVerification.crawl_host_silence(engine, ip) do
      :silent -> :exempt
      :not_silent -> policy({:unverified, :error}, ip, engine)
      :unknown -> policy({:unverified, :skipped}, ip, engine)
    end
  end

  defp policy({:unverified, :not_public}, _ip, _engine), do: :exempt

  defp policy({:unverified, :error}, ip, _engine) do
    if CrawlerVerification.resolver_failing?() and not CrawlerVerification.network_flagged?(ip),
      do: :exempt,
      else: :counted
  end

  defp policy({:unverified, reason}, ip, _engine) when reason in [:pending, :skipped] do
    if CrawlerVerification.network_flagged?(ip), do: :counted, else: :exempt
  end

  # Outside the only list that could vouch for the claim (#2852): counted
  # once the list has had its grace to name the client and still does not,
  # never on a lagging list alone. Not tallied during the grace.
  defp policy({:unverified, :not_listed}, ip, engine) do
    if CrawlerVerification.network_flagged?(ip) or
         CrawlerVerification.listing_overdue?(engine, ip),
       do: :counted,
       else: :exempt
  end

  # Nothing to check it against (#3450, #3503): the client's own misses are
  # the evidence, tallied per /64 over IPv6 and per address over IPv4 (an
  # IPv4-mapped address is the IPv4 client it carries: `block_cidr/1`).
  defp policy({:unverified, :unverifiable}, ip, _engine) do
    if CrawlerVerification.network_flagged?(ip), do: :counted, else: :tallied
  end

  defp bait?(path) do
    normalized = path |> String.downcase() |> String.trim_trailing("/")

    Enum.any?(config()[:bait_paths], fn bait ->
      bait = String.downcase(bait)
      normalized == bait or String.starts_with?(normalized, bait <> "/")
    end)
  end

  # One normalised spelling for the counter key and the rule: IPv4 is a /32, an
  # IPv6 address (not a mapped IPv4) is its /64.
  defp block_cidr(ip) do
    text = ip |> :inet.ntoa() |> to_string()

    case Cidr.parse(text) do
      {:ok, {:inet, _, _} = cidr} ->
        {:ok, Cidr.format(cidr)}

      {:ok, {:inet6, _, _}} ->
        with {:ok, cidr} <- Cidr.parse(text <> "/64"), do: {:ok, Cidr.format(cidr)}

      _invalid ->
        :error
    end
  end

  # ---- the off-request part -------------------------------------------------

  # `:async_analytics` is off under test, where a detached task would run
  # outside the SQL sandbox connection. `start_child/2` is a call, so a
  # restarting supervisor exits the caller; this sits on the error path.
  defp dispatch(ctx) do
    if Application.get_env(:kiln_cms, :async_analytics, true) do
      Task.Supervisor.start_child(KilnCMS.TaskSupervisor, fn -> run(ctx) end)
    else
      run(ctx)
    end
  catch
    :exit, _reason -> :ok
  end

  defp run(ctx) do
    # Once blocked, stop charging: the counters would only grow.
    if not IpBlocklist.blocked?(ctx.org_id, ctx.ip) do
      case tripped(ctx, config()) do
        nil -> :ok
        {reason, limit} -> trip(ctx, reason, limit, config())
      end
    end

    :ok
  rescue
    _error ->
      Logger.warning("ScannerGuard: could not count a 404; failing open")
      :ok
  catch
    :exit, _reason -> :ok
  end

  # `{reason, crossed_limit}` for the threshold this miss crossed, else nil.
  defp tripped(ctx, config) do
    window = config[:window_ms]

    miss = miss_verdict(ctx.claim, ctx.key, window, config[:threshold])

    bait =
      if ctx.bait?,
        do: verdict(ThrottleStore.hit(@bait_bucket, ctx.key, window, config[:bait_threshold])),
        else: :allow

    cond do
      bait == :deny -> {"bait_path", config[:bait_threshold]}
      miss == :deny -> {"miss_threshold", config[:threshold]}
      true -> nil
    end
  end

  defp miss_verdict(:exempt, _key, _window, _threshold), do: :allow

  defp miss_verdict(:counted, key, window, threshold),
    do: verdict(ThrottleStore.hit(@miss_bucket, key, window, threshold))

  # The allowance first; past it, the miss counts like any other (#3450).
  defp miss_verdict(:tallied, key, window, threshold) do
    case verdict(ThrottleStore.hit(@allowance_bucket, key, window, threshold)) do
      :allow -> :allow
      :deny -> miss_verdict(:counted, key, window, threshold)
    end
  end

  defp verdict({:allow, _count}), do: :allow
  defp verdict({:deny, _retry_after}), do: :deny

  defp trip(ctx, reason, limit, config) do
    # Claim the trip once per block window: only the first caller writes.
    case ThrottleStore.hit(@trip_bucket, ctx.key, config[:block_ms], 1) do
      {:allow, 1} -> block(ctx, reason, limit, config)
      _already_claimed -> :ok
    end
  end

  defp block(ctx, reason, limit, config) do
    cond do
      recent_sign_in?(ctx) -> :ok
      at_cap?(ctx) -> log_skip("at the automatic rule cap")
      true -> create_rule(ctx, reason, limit, config)
    end
  end

  defp create_rule(ctx, reason, limit, config) do
    params = %{
      cidr: ctx.cidr,
      note: @note,
      expires_at: DateTime.add(DateTime.utc_now(), config[:block_ms], :millisecond),
      confirm_self_block: true
    }

    case CMS.create_ip_block_rule(params,
           actor: SystemActor.resolve(:scanner_guard),
           tenant: ctx.org_id
         ) do
      {:ok, _rule} ->
        announce(ctx, reason, limit, config)

      {:error, _error} ->
        # An active duplicate (already blocked), a refused range or a database
        # fault: nothing to report, and no address in the log.
        log_skip("could not store the rule")
    end
  end

  defp announce(ctx, reason, limit, config) do
    :telemetry.execute([:kiln_cms, :scanner_guard, :blocked], %{count: 1}, %{reason: reason})

    metadata = %{
      "reason" => reason,
      "count" => limit,
      "window_minutes" => div(config[:window_ms], 60_000),
      "block_minutes" => div(config[:block_ms], 60_000)
    }

    # A client claim, kept so a likely lure can be told from a plain scanner.
    metadata =
      if ctx.fetch_metadata?, do: Map.put(metadata, "fetch_metadata", true), else: metadata

    Recorder.record_after_commit(:ip_auto_blocked,
      tenant: ctx.org_id,
      request: ctx.request,
      metadata: metadata
    )
  end

  # A person who signed in from this address recently is not a scanner. A read
  # that cannot be made leans toward not blocking.
  defp recent_sign_in?(ctx) do
    since = DateTime.add(DateTime.utc_now(), -@recent_sign_in_hours * 3_600, :second)

    case ctx.request.ip &&
           Security.sign_in_events_from_ip(ctx.request.ip, since,
             actor: SystemActor.resolve(:scanner_guard),
             tenant: ctx.org_id,
             authorize_with: :error,
             query: [limit: 1]
           ) do
      {:ok, [_ | _]} -> true
      {:ok, []} -> false
      nil -> false
      {:error, _error} -> true
    end
  end

  defp at_cap?(ctx) do
    now = DateTime.utc_now()
    cap = max_auto_rules()

    query =
      CMS.IpBlockRule
      |> Ash.Query.filter(
        not is_nil(expires_at) and expires_at > ^now and source == ^:scanner_guard
      )
      |> Ash.Query.select([:id])
      |> Ash.Query.limit(cap)

    case CMS.list_ip_block_rules(
           actor: SystemActor.resolve(:ip_block),
           tenant: ctx.org_id,
           authorize_with: :error,
           query: query
         ) do
      {:ok, rules} -> length(rules) >= cap
      {:error, _error} -> true
    end
  end

  defp log_skip(why), do: Logger.warning("ScannerGuard: block skipped, #{why}")
end
