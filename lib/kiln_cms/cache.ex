defmodule KilnCMS.Cache do
  @moduledoc """
  In-BEAM cache (Cachex) for the public content-delivery hot path.

  Published content fetched by slug is cached per `{type, slug}` so repeated
  requests for the same page skip the database. Entries carry a safety-net TTL
  and are invalidated precisely on any write that affects published content (see
  `KilnCMS.CMS.Changes.BustContentCache`).

  In keeping with the project's minimal-ops goal this is in-process only (no
  Redis/Dragonfly); a shared multi-node cache is deferred until measured (D2).
  A few keys are the exception to what that costs on a cluster —
  `bust_code_injection/1`, `bust_branding/1`, `bust_feed_policy/1`,
  `bump_head_generation/1`, and a content write's own busts
  (`bust_everywhere/3` and `bust_listings_everywhere/3`) reach every node via
  `KilnCMS.Cache.ClusterBust`, because an operator deleting an executing
  script, an admin turning off full-text syndication (#719), a `<head>`
  settings save that must move the delivery ETag (#1079), or an editor
  unpublishing, trashing or gating a live page should not have to wait out a
  TTL on the nodes they did not happen to hit (#739). Re-fire waves and
  automation rules still bust per record with the node-local `bust/3`; see
  there for why.

  The generation tokens (`head_generation/1`, `menus_generation/1`) and each
  site's last-known admin allowlist live in a second, small instance of their
  own (`generation_cache_name/0`), not in this one. They are values that must
  *move* and never come back: a full clear (`bust_published/0`,
  `flush_delivery/0`) or the size cap's eviction would otherwise drop them
  back to an earlier value, and a browser still holding the ETag built from it
  would get a stale 304 (#2502). That instance has no size cap and nothing
  clears it.

  ## A fill that straddles a write

  A miss reads the source and then stores what it read. A write commits and
  then busts. When the commit and the bust both land between a miss's read and
  its store, the bust deletes nothing and the store puts back the value the
  write replaced, until the TTL: an hour for published content, minutes or
  seconds for a site's settings. So every fill here stores through
  `KilnCMS.Cache.FillGuard.put/5`, which discards a value whose fill began
  before a bust of its key, a prefix of its key, or the whole cache, and every
  bust and clear goes through `FillGuard` too (#3431). The request whose fill
  read the old value is still answered with it, once. A request that joined
  that fill as a deduplicated waiter is not: it may have arrived after the
  write's bust, so when the fill was discarded, or stored and busted since, it
  computes its own answer, in the caller and uncached. (A `nil`, which is never
  stored, is handed to every waiter as it is.) The next miss reads the
  committed row.

  A fill begins when its fallback starts to run. A fallback that also uses
  something its caller read earlier (the request's site, a type descriptor)
  can hold a value older than that, so its caller passes `fetch/4` a `:began`
  taken before the earliest of those reads.
  `KilnCMS.Cache.FillGuardSourceTest` keeps any other write out of `lib/`.

  ## A fetch from a process that holds a database connection

  A miss normally runs its fallback on a Cachex courier process, which
  deduplicates concurrent misses on one key. That process has no connection of
  its own, so a fallback that reads the database checks out a *second* pool
  connection while the caller still holds its first. When the caller holds one
  (inside a transaction, such as an action's `after_action` hook, or inside
  `Repo.checkout/1`) that is a deadlock waiting for a busy pool: transactions waiting on connections
  that only finishing transactions give back (#2823). Under the SQL sandbox it
  is a certain one: the courier is routed to the caller's single connection,
  which the caller holds while it waits, so the sandbox drops the courier's
  checkout after about a second and the caller's own fallback is served.

  So `fetch/3` and the published-content fetches check `KilnCMS.Repo.checked_out?/0`
  first (a registry ETS lookup and a process-dictionary lookup). When the caller
  holds a connection, a cached value is still served, but a miss runs the
  fallback **in the caller**, on the connection it already holds, and the cache
  entry is **not stored**: the value may come from an uncommitted transaction
  that is still to roll back. (`KilnCMS.Security.AdminAllowlist`'s fallback,
  which also records a last-known list, skips that write inside a
  transaction for the same reason.) The trade-offs: concurrent misses inside
  transactions are not deduplicated, which is write traffic only; and a
  fallback query that fails at the SQL level aborts the caller's transaction,
  where on the courier it only failed the fallback. A fallback that rescues
  the error and degrades (`KilnCMS.OrgSettings` logs "lookup failed, serving
  the fallback") still leaves the transaction aborted, so its next statement
  or the commit fails with `25P02`: read that log line next to the write's
  error as its cause. `KilnCMS.CMS.Severity` and
  `KilnCMS.Compliance.Settings.for_org_uncached/1` made the same choice for
  their own reads.

  Set `config :kiln_cms, KilnCMS.Cache, enabled: false` to bypass the cache
  (every read hits the source) without removing the supervised process.
  """
  import Cachex.Spec, only: [hook: 1]

  alias KilnCMS.Cache.ClusterBust
  alias KilnCMS.Cache.FillGuard

  require Logger

  @cache :kiln_cms_content_cache

  # Safety net only — invalidation is normally driven by content writes.
  @ttl :timer.minutes(60)

  # Marks a fallback that raised, carried back through Cachex uncached (see
  # `fetcher/3`). Namespaced so it can never be mistaken for a cached value.
  @raised :"$kiln_cms_cache_fallback_raised"

  # Marks a value the fallback computed and offered to `FillGuard.put/5`,
  # carried back through Cachex as `{:ignore, {@filled, owner, value, put}}`
  # with the pid of the caller whose closure ran it and `{verdict, began}`:
  # what the put answered, and when the fill began (see `fetcher/3` and
  # `filled/5`).
  @filled :"$kiln_cms_cache_fallback_filled"

  # Hard cap on cached entries. Without it an anonymous flood of distinct slugs
  # (one entry per `{type, slug, locale}`) could grow the cache without bound.
  # An evented LRW policy reclaims ~10% of entries once the cap is hit.
  @max_entries 10_000

  # Values that must outlive a clear of `@cache` (#2502) — see the moduledoc.
  # Routed here by key prefix (`store_for/1`), so the key names are unchanged.
  @generation_cache :kiln_cms_generation_cache
  @generation_prefixes ["head_generation:", "menus_generation:", "admin_allowlist:last_known:"]

  @doc "The Cachex instance name (started in the application supervision tree)."
  def cache_name, do: @cache

  @doc """
  The Cachex instance holding the generation tokens and last-known allowlists
  (#2502), started in the application supervision tree. No size cap, no
  default TTL, and no clear reaches it: it holds two tokens per site plus one
  allowlist, and it exists so a clear or an eviction of `cache_name/0` cannot
  move any of them backwards.

  It also holds `KilnCMS.Cache.FillGuard`'s bust marks (#2972), under tuple
  keys that `store_for/1` never routes to and that expire on their own. Those
  are written inside a transaction on the guarded cache, not on this one.

  Every write to it holds the key's lock: a first read mints through
  `Cachex.get_and_update/3`, and a put goes through `put_routed/3`, which wraps
  it in `Cachex.transaction/3`. A plain `Cachex.put/3` only checks for a lock
  before writing from its own process, so it could land between a first read's
  read and its commit and be overwritten by the minted token.
  """
  def generation_cache_name, do: @generation_cache

  @doc false
  # Which instance holds `key`. Public because `KilnCMS.Cache.ClusterBust`
  # routes the `{:put_keys, …}` it receives through it: during a rolling deploy
  # a node running the release before #2502 still broadcasts head-generation
  # tokens and last-known allowlists that way.
  @spec store_for(term()) :: atom()
  def store_for(key) when is_binary(key) do
    if String.starts_with?(key, @generation_prefixes), do: @generation_cache, else: @cache
  end

  def store_for(_key), do: @cache

  @doc false
  # Write `value` under `key` in the instance `store_for/1` names. A
  # generation-store key is written inside a transaction on that key, in the
  # cache's lock queue, so it serializes with a first read's mint
  # (`first_generation/1`) rather than racing it. Public because
  # `KilnCMS.Cache.ClusterBust` writes the pairs a `{:put_keys, …}` carries
  # through it, on the sending node and on every receiving one.
  @spec put_routed(term(), term(), keyword()) :: term()
  def put_routed(key, value, opts \\ []) do
    case store_for(key) do
      @generation_cache ->
        Cachex.transaction(@generation_cache, [key], fn ->
          Cachex.put(@generation_cache, key, value, opts)
        end)

      cache ->
        Cachex.put(cache, key, value, opts)
    end
  end

  @doc """
  Supervisor child spec for the content cache, bounded to `#{@max_entries}`
  entries by an evented least-recently-written eviction policy. Used in place of
  a bare `{Cachex, ...}` child so the public content hot path can't be turned
  into an unbounded-memory DoS.
  """
  def child_spec(_arg) do
    # `transactions: true`: `KilnCMS.Cache.FillGuard` orders fills and busts
    # by transaction, in this instance's own lock queue.
    Supervisor.child_spec(
      {Cachex,
       name: @cache,
       transactions: true,
       hooks: [hook(module: Cachex.Limit.Evented, args: {@max_entries, [reclaim: 0.1]})]},
      id: __MODULE__
    )
  end

  # The two cached shapes of a published `{type, slug, locale}`. Both delivery
  # paths resolve the same coordinates but cache *different* values — the bare
  # record (headless/artifact delivery, `Firing.Delivery.published/4`) vs the
  # media-enriched HTML payload map (`ContentController`). They must never share
  # a key: whichever path seeded first would hand the other a shape it can't
  # render (a FunctionClauseError 500), so each shape gets its own namespace and
  # `bust/3` drops both.
  #
  # The `payload` namespace is the ANONYMOUS, `:public`-only shape (#337 Phase 2).
  # Member and paywall-teaser renders bypass this cache entirely — never add an
  # audience axis to this key. Correctness would then depend on canonically
  # serialising a SET into a string, and any slip would serve gated blocks to
  # anonymous readers. See `docs/memberships.md`.
  @shapes ["record", "payload"]

  @doc """
  Return the cached **bare published record** for `{type, slug, locale}`, or
  compute it with `fun`, caching a non-nil result. Keyed by locale so each
  locale variant (and the fallback-chain result served for a missing one)
  caches separately. A `nil` (not found) is never cached, so newly published
  content appears immediately. Falls back to `fun` if the cache is disabled or
  the backend errors.

  This is the headless-delivery shape (`KilnCMS.Firing.Delivery.published/4`);
  the HTML controller's enriched payload lives under its own namespace via
  `fetch_published_payload/5`.
  """
  @spec fetch_published(Ash.UUID.t(), String.t(), String.t(), String.t(), (-> any())) :: any()
  def fetch_published(org_id, type, slug, locale, fun) when is_function(fun, 0) do
    fetch_shaped("record", org_id, type, slug, locale, fun)
  end

  @doc """
  Like `fetch_published/5`, but for the HTML delivery **payload** shape
  (`%{record, blocks, translations}`, see `KilnCMSWeb.ContentController`).
  Cached under a separate key namespace so it can never collide with the bare
  record cached by `fetch_published/5` for the same `{type, slug, locale}`.
  """
  @spec fetch_published_payload(Ash.UUID.t(), String.t(), String.t(), String.t(), (-> any())) ::
          any()
  def fetch_published_payload(org_id, type, slug, locale, fun) when is_function(fun, 0) do
    fetch_shaped("payload", org_id, type, slug, locale, fun)
  end

  defp fetch_shaped(shape, org_id, type, slug, locale, fun) do
    if enabled?(),
      do: fetch_published_cached(shape, org_id, type, slug, locale, fun),
      else: fun.()
  end

  # `Cachex.fetch` deduplicates concurrent fallback executions per key
  # (Courier), so a burst of requests for a hot page right after an
  # invalidation computes the value once instead of stampeding the DB.
  #
  # The read is ours rather than `Cachex.fetch`'s because the reply tags alone
  # cannot say who was served how (#1377). Cachex answers the fetch that ran
  # the fallback with `{:commit, value}` and every caller it deduplicated with
  # `{:ok, value}` — but `{:ok, value}` is also the shape of a plain cache hit,
  # so counting that clause as `:hit` records the N-1 coalesced waiters of a
  # stampede as hits and the hit-rate graph looks healthiest exactly when the
  # cache is failing. What separates the two is whether the entry existed when
  # this request ARRIVED, which only a read taken before the fetch can answer.
  # `Cachex.Actions.Fetch` takes the same read before dispatching to the
  # Courier, so a hit still costs one ETS lookup and only the miss path pays a
  # second one.
  #
  # A miss from a caller that holds a database connection is computed here and
  # not stored, as in `fetch/3` (moduledoc); it is still a `:miss`.
  defp fetch_published_cached(shape, org_id, type, slug, locale, fun) do
    key = key(shape, org_id, type, slug, locale)

    case Cachex.get(@cache, key) do
      {:ok, value} when not is_nil(value) ->
        emit(:hit, value)

      _miss ->
        if holding_connection?(),
          do: emit(:miss, fun.()),
          else: fetch_published_uncached(key, fun)
    end
  end

  # Reached only after the read above found nothing, so `{:ok, value}` here is
  # a value someone else's in-flight fallback produced — a coalesced waiter,
  # the shape a stampede is made of — and never a hit.
  #
  # The fallback stores its own value (`fetcher/3`) and answers `{:ignore, _}`,
  # which Cachex hands unchanged to the owner and every waiter, so the owner is
  # told apart by the pid the reply carries. A waiter whose fill was discarded
  # computes its own value (`filled/5`) and is still counted as coalesced: it
  # joined someone else's fill, which is what that count measures (#1377).
  defp fetch_published_uncached(key, fun) do
    case Cachex.fetch(@cache, key, fetcher(fun, @ttl, nil)) do
      {:ignore, {@filled, owner, value, _put}} when owner == self() ->
        emit(:miss, value)

      {:ignore, {@filled, owner, value, put}} ->
        emit(:coalesced, filled(key, owner, value, put, fun))

      {:commit, value} ->
        emit(:miss, value)

      {:ok, value} ->
        emit(:coalesced, value)

      {:ignore, {@raised, kind, reason, stack}} ->
        :erlang.raise(kind, reason, stack)

      {:ignore, value} ->
        emit(:miss, value)

      other ->
        degraded(key, other, fun)
    end
  end

  # What a caller is served from a fill's reply. The owner, and a waiter whose
  # fill was stored (or could not be checked, `:not_stored`: a cache outage
  # must not turn every waiter into a database read), get the fill's value.
  # A waiter whose fill was discarded may have missed after the write's bust,
  # so the value read before the commit is not its answer: it runs `fun` here,
  # directly and uncached, never back through `Cachex.fetch`. A raise there is
  # the caller's own, as on the hold-a-connection path.
  #
  # So does a waiter whose fill was stored and then busted. The Courier keeps a
  # finished fill joinable until it has handled its reply, so a caller that
  # missed after the bust can still be handed the value the bust deleted. If
  # that caller is itself filling a value built from this one, it began after
  # the bust, and nothing would stop it storing the old answer.
  defp filled(_key, owner, value, _put, _fun) when owner == self(), do: value

  defp filled(key, _owner, value, {verdict, began}, fun) do
    if verdict == :discarded or FillGuard.busted?(@cache, key, began), do: fun.(), else: value
  end

  # A fallback that raises is not an exceptional case on the delivery path: a
  # request for a slug that does not exist reaches a bang code interface and
  # `Ash.Error.Query.NotFound` is how the controller learns to send a 404.
  #
  # Left to Cachex that raise is rescued inside the Courier's worker into a
  # `{:error, %Cachex.Error{}}` — a message and a stack, not the caller's own
  # exception, and nothing a `rescue` clause can match by type. The pre-#1376
  # code recovered the real exception by re-running the fallback in the caller,
  # which meant every caller of a burst re-ran it: one 404 on a hot URL, N
  # database reads. Catching it here keeps the single execution the Courier
  # arranged and hands each caller the original exception with its original
  # stack, so `rescue` still matches and the compute still happens once.
  #
  # `{:ignore, _}` is the one reply Cachex hands unchanged to the owner AND to
  # every deduplicated waiter, and it caches nothing — exactly what a failed
  # compute needs.
  #
  # A value is never committed through Cachex either: the fallback stores it
  # itself through `FillGuard.put/5` (moduledoc, "A fill that straddles a
  # write"), with `began` taken before it reads, and answers `{:ignore, _}`.
  # The put is outside the `try`, and never raises. It uses `Cachex.put/4`, so
  # the size cap's hook still sees every stored fill. `owner` is the caller
  # whose closure this is: the Courier runs only the first caller's. The put's
  # verdict rides along, so a waiter can tell a discarded value from a stored
  # one (`filled/5`): the owner is served what it read, once, but a waiter
  # whose fill was discarded computes again. A `nil` (not found) is never
  # stored, so newly published content appears at once.
  #
  # `began` is `nil` unless the caller took its own (`fetch/4`).
  defp fetcher(fun, ttl, began) do
    owner = self()

    fn key ->
      began = began || FillGuard.begin()

      case compute(fun) do
        {:ok, nil} ->
          {:ignore, nil}

        {:ok, value} ->
          verdict = FillGuard.put(@cache, key, value, [expire: ttl], began)
          {:ignore, {@filled, owner, value, {verdict, began}}}

        {:raised, kind, reason, stack} ->
          {:ignore, {@raised, kind, reason, stack}}
      end
    end
  end

  defp compute(fun) do
    {:ok, fun.()}
  catch
    kind, reason -> {:raised, kind, reason, __STACKTRACE__}
  end

  # The degrade is counted BEFORE it is run: the recompute is the same fallback
  # that just failed, so it may well raise, and counting afterwards would lose
  # the event for the callers that need it counted most.
  defp degraded(key, reason, fun) do
    count(:error)
    degrade(key, reason, fun)
  end

  # What is left in the error arm once `fetcher/3` has taken the raises out of
  # it is the cache itself failing: the Courier's worker was killed, or there is
  # no cache process to answer. The deduplication this module exists for did not
  # happen, and every blocked caller lands here at once — so the degrade
  # direction is chosen rather than silent (#1376). Compute in the caller, so a
  # dead courier does not take the site down with it, but log it (and, on the
  # published path, count it as `:error`), because N callers each recomputing —
  # N sitemap rebuilds, on the generic path — is the stampede the Courier was
  # guarding against, and it has to be visible while it is happening. A silent
  # per-caller recompute is what made it invisible before.
  #
  # Retrying through Cachex instead would put the same failing call back in
  # front of the same broken courier, one more round trip before arriving here
  # anyway.
  defp degrade(key, reason, fun) do
    Logger.warning(
      "cache fetch failed for #{inspect(key)} (#{inspect(reason)}); computing in the " <>
        "caller — per-key deduplication is degraded for the duration"
    )

    fun.()
  end

  # Emit a content-cache lookup event (for cache-hit-rate dashboards, #206) and
  # return `value` unchanged.
  defp emit(result, value) do
    count(result)
    value
  end

  defp count(result),
    do: :telemetry.execute([:kiln_cms, :cache, :content], %{count: 1}, %{result: result})

  @doc """
  Generic cache-aside helper: return the value cached under `key`, or compute it
  with `fun` and cache it for `ttl` milliseconds (a non-`nil` result; a `nil` is
  recomputed each call, as in `fetch_published/4`). Cleared by `bust_published/0`
  along with everything else, so it stays fresh on writes.

  Called while the caller holds a database connection (inside a transaction or
  a `Repo.checkout/1`), a miss is computed in the caller and not stored; see
  the moduledoc.

  `:began` is a `KilnCMS.Cache.FillGuard.begin/0` token, for a `fun` that uses
  something the caller read before this call. Take it before the earliest such
  read (for a request's site, `KilnCMSWeb.Tenant.resolution_began/1`), or a
  bust landing between that read and this call goes unseen and the old value is
  stored.
  """
  @spec fetch(term(), pos_integer(), (-> any()), began: integer() | nil) :: any()
  def fetch(key, ttl, fun, opts \\ []) when is_function(fun, 0) do
    if enabled?(), do: fetch_enabled(key, ttl, fun, opts[:began]), else: fun.()
  end

  # A hit is served from the store before anything asks the Repo, so a hit
  # never depends on the Repo being started (a hit during a Repo restart, or
  # early in boot, is served as it was). Only a miss checks whether the caller
  # holds a database connection (see "A fetch from a process that holds a
  # database connection" in the moduledoc): if it does, the miss is computed
  # here on that connection and stored nothing; a raise propagates as it is, as
  # the courier path re-raises it. Otherwise the courier computes and stores it.
  defp fetch_enabled(key, ttl, fun, began) do
    case Cachex.get(@cache, key) do
      {:ok, value} when not is_nil(value) ->
        value

      _miss ->
        if holding_connection?(), do: fun.(), else: fetch_cached(key, ttl, fun, began)
    end
  end

  # Stampede-safe like `fetch_published/4` — one concurrent rebuild per key
  # (this also guards the sitemap, whose rebuild is expensive, which is why the
  # `{:error, _}` arm degrades through the same logged path rather than letting
  # every blocked caller rebuild a sitemap at once, #1376).
  defp fetch_cached(key, ttl, fun, began) do
    case Cachex.fetch(@cache, key, fetcher(fun, ttl, began)) do
      {:ignore, {@filled, owner, value, put}} -> filled(key, owner, value, put, fun)
      {:ok, value} -> value
      {:commit, value} -> value
      {:ignore, {@raised, kind, reason, stack}} -> :erlang.raise(kind, reason, stack)
      {:ignore, value} -> value
      other -> degrade(key, other, fun)
    end
  end

  @doc """
  Invalidate every locale variant of a single published record (`{type, slug}`).

  The precise alternative to `bust_published/0`: a publish or edit drops only the
  keys for the affected record instead of clearing the whole cache. All locales
  are busted because a request for a missing locale caches the record its
  fallback chain (`KilnCMS.I18n.Fallback`) landed on under the *requested*
  locale's key (same slug), so a single slug can live under several locale
  keys. Both cached shapes (bare record + HTML payload) are dropped.

  **This node only**: every other node keeps its entries until the TTL. That
  is on purpose for its callers, the re-fire waves (`KilnCMS.Firing.FireWorker`,
  `KilnCMS.Firing.RefireWorker`) and automation rules
  (`KilnCMS.Automation.RuleWorker`). A wave can touch thousands of documents
  (#3632), and one broadcast per document would queue ahead of the
  code-injection and other security busts in the single
  `KilnCMS.Cache.ClusterBust` process. A content write busts with
  `bust_everywhere/3` instead, and so does the one wave that must not wait for
  the TTL: a wave started by withdrawing a document, whose body the pages
  embedding it hold under their own keys (`KilnCMS.Firing.RefireWorker`,
  "Which nodes drop the page").
  """
  @spec bust(Ash.UUID.t(), String.t(), String.t()) :: :ok
  def bust(org_id, type, slug) when is_binary(type) and is_binary(slug) do
    if enabled?(), do: FillGuard.bust(@cache, record_keys(org_id, type, slug))

    :ok
  end

  @doc """
  `bust/3` on every node: drop every locale variant of both cached shapes of
  one published record here, then ask the other nodes to do the same through
  `KilnCMS.Cache.ClusterBust.broadcast/1`.

  For a content write (`KilnCMS.CMS.Changes.BustContentCache`): an unpublish,
  a trash, or an audience change on a live page must stop the anonymous HTML
  on every node, not only on the one that took the write. Same best-effort
  guarantee as every `ClusterBust` message; the TTL is the backstop.

  Also for the re-fire of each page embedding a withdrawn document
  (`KilnCMS.Firing.RefireWorker`, "Which nodes drop the page"): that page's
  payload carries the withdrawn body, and the withdrawing write's own bust
  names only the withdrawn document's keys.
  """
  @spec bust_everywhere(Ash.UUID.t(), String.t(), String.t()) :: :ok
  def bust_everywhere(org_id, type, slug) when is_binary(type) and is_binary(slug) do
    if enabled?(), do: ClusterBust.broadcast(record_keys(org_id, type, slug))

    :ok
  end

  defp record_keys(org_id, type, slug) do
    for locale <- KilnCMS.I18n.locales(),
        shape <- @shapes,
        do: key(shape, org_id, type, slug, locale)
  end

  @doc """
  Cache key for a site's dynamic content-type registry (D17) descriptors.
  Per-org (epic #336): a `TypeDefinition` belongs to one site, so each org caches
  its own registry and one site's dynamic types never leak into another's.
  """
  def type_registry_key(org_id), do: "content_types:dynamic:#{org_id}"

  @doc """
  Cache key for the names of a site's archived dynamic content types
  (`KilnCMS.CMS.ContentTypes.scope_group_for_stored_name/2`) — busted with the
  type registry.
  """
  @spec archived_type_names_key(Ash.UUID.t()) :: String.t()
  def archived_type_names_key(org_id), do: "content_types:archived_names:#{org_id}"

  @doc "Cache key for a site's archived type names by definition id (`KilnCMS.CMS.ContentTypes.grant_key/2`) — busted with the type registry."
  @spec archived_types_key(Ash.UUID.t()) :: String.t()
  def archived_types_key(org_id), do: "content_types:archived_types:#{org_id}"

  @doc "Cache key for a site's private fields (`KilnCMS.CMS.PrivateFields`) — busted with the type registry."
  @spec private_fields_key(Ash.UUID.t()) :: String.t()
  def private_fields_key(org_id), do: "content_types:private_fields:#{org_id}"

  @doc "Cache key for a site's name fields (`KilnCMS.CMS.NameFields`) — busted with the type registry."
  @spec name_fields_key(Ash.UUID.t()) :: String.t()
  def name_fields_key(org_id), do: "content_types:name_fields:v2:#{org_id}"

  @doc "Cache key for a site's search synonym rules (`KilnCMS.Search.Synonyms`)."
  @spec search_synonyms_key(Ash.UUID.t()) :: String.t()
  def search_synonyms_key(org_id), do: "search_synonyms:#{org_id}"

  @doc """
  Drop a site's cached search synonym rules on every node, so a rule saved in
  the console applies to the next search wherever it lands.
  """
  @spec bust_search_synonyms(Ash.UUID.t()) :: :ok
  def bust_search_synonyms(org_id) do
    if enabled?(), do: ClusterBust.broadcast([search_synonyms_key(org_id)])
    :ok
  end

  @doc "Key for the per-org name-term dictionary (`KilnCMS.Search.NameTerms`)."
  @spec name_terms_key(Ash.UUID.t()) :: String.t()
  def name_terms_key(org_id), do: "search:name_terms:v2:#{org_id}"

  @doc """
  Cache key for one owner's custom-field definitions on a site
  (`KilnCMS.CMS.CustomFieldRegistry`, #2357). `owner` is built by that module
  (`type:<type>`, `definition:<uuid>`, `all_dynamic`), never taken from a
  request. Busted, every owner of the site at once, by
  `bust_type_registry/1`.
  """
  @spec field_definitions_key(Ash.UUID.t(), String.t()) :: String.t()
  def field_definitions_key(org_id, owner), do: field_definitions_prefix(org_id) <> owner

  # The one place the shape of that key's site segment is written, so the bust
  # below cannot drift from it and silently match nothing.
  defp field_definitions_prefix(org_id), do: "content_types:field_definitions:#{org_id}:"

  @doc """
  Drop a site's cached dynamic-type registry so a `TypeDefinition` write is
  visible on the next request instead of waiting out the TTL. Like the sitemap
  key, this aggregate isn't touched by per-record `bust/3`, so
  `Changes.BustTypeRegistry` calls it explicitly with the writing record's org.

  Every key is dropped on **every node**, not only the one that took the
  write: the site's cached custom-field definitions (`field_definitions_key/2`)
  through `KilnCMS.Cache.ClusterBust.broadcast_prefix/1`, and the rest (the type
  registry and its archived names, name, private and calendar fields, the exported delivery schema
  and the syndicated types) through `KilnCMS.Cache.ClusterBust.broadcast/1`. A
  type or field change therefore shows on every node at once instead of after
  the TTL. Its callers run after the commit, so a broadcast cannot be undone by
  a fill that read the old row.
  """
  @spec bust_type_registry(Ash.UUID.t()) :: :ok
  def bust_type_registry(org_id) do
    if enabled?() do
      ClusterBust.broadcast_prefix(field_definitions_prefix(org_id))

      # The list the controller accepts, so a new format cannot miss its bust.
      formats =
        for format <- KilnCMS.SchemaExport.served_formats(),
            do: delivery_schema_key(org_id, format)

      ClusterBust.broadcast(
        [
          type_registry_key(org_id),
          archived_type_names_key(org_id),
          archived_types_key(org_id),
          name_fields_key(org_id),
          private_fields_key(org_id),
          calendar_types_key(org_id),
          delivery_schema_key(org_id)
        ] ++
          formats ++
          [
            delivery_schema_graphql_key(org_id),
            # `has_published_feed` is half of `KilnCMS.Feeds.syndicated?/2`, so a
            # type write changes which types syndicate as surely as a settings
            # save does.
            syndicated_types_key(org_id)
          ]
      )
    end

    :ok
  end

  @doc """
  Cache key for a site's exported delivery JSON Schema (#430).

  Busted from `bust_type_registry/1` rather than on its own, because the schema
  is derived from exactly what that function already invalidates: the dynamic
  type registry and the custom-field definitions. `Changes.BustTypeRegistry`
  fires on every `TypeDefinition` **and** `FieldDefinition` write, so the
  invalidation is exact and costs nothing extra.
  """
  @spec delivery_schema_key(Ash.UUID.t()) :: String.t()
  def delivery_schema_key(org_id), do: "delivery_schema:#{org_id}"

  @doc """
  The same document rendered in another `GET /api/schema` format (one of
  `KilnCMS.SchemaExport.served_formats/0`). Its own key per format, busted with
  the JSON one by `bust_type_registry/1`; the JSON key is unchanged.
  """
  @spec delivery_schema_key(Ash.UUID.t(), String.t()) :: String.t()
  def delivery_schema_key(org_id, format), do: "delivery_schema:#{org_id}:#{format}"

  @doc """
  The JSON document built with `graphql: true` (#2363), which a
  `GET /api/schema?format=kotlin-graphql&package=...` request re-emits in the
  caller's package rather than caching one body per package. Not a served
  format of its own; busted with the others by `bust_type_registry/1`.
  """
  @spec delivery_schema_graphql_key(Ash.UUID.t()) :: String.t()
  def delivery_schema_graphql_key(org_id), do: "delivery_schema:#{org_id}:graphql-document"

  @doc """
  Cache key for which of a site's content types are event-shaped (#480).

  Its own key rather than a slice of the type registry, because the answer
  depends on `FieldDefinition` rows and not on `TypeDefinition` ones — a
  `datetime_range` field being added is what changes it. Both writes bust it
  (`Changes.BustTypeRegistry` runs on each), so the TTL is a backstop rather
  than the mechanism.
  """
  @spec calendar_types_key(Ash.UUID.t()) :: String.t()
  def calendar_types_key(org_id), do: "content_types:calendar:#{org_id}"

  @doc """
  Cache key for a site's resolved white-label branding tokens (#48). Per-org:
  each site caches its own `%KilnCMS.Branding{}`.
  """
  def branding_key(org_id), do: "branding:#{org_id}"

  @doc """
  Drop a site's cached branding so a settings save is visible on the next
  request instead of waiting out the TTL. Per-record `bust/3` doesn't touch this
  aggregate key, so `Changes.BustBranding` calls it explicitly.

  Cluster-wide (#739), for the reason `bust_code_injection/1` gives: these two
  keys hold the same shape of thing, and there is no reason for one of them to
  reach every node and the other not to.
  """
  @spec bust_branding(Ash.UUID.t()) :: :ok
  def bust_branding(org_id) do
    if enabled?(), do: ClusterBust.broadcast([branding_key(org_id)])
    :ok
  end

  @doc """
  Cache key for a site's resolved session policy (#2246) —
  `KilnCMS.Accounts.IdleTimeout.policy/1`, read on every signed-in request.
  """
  @spec session_policy_key(Ash.UUID.t()) :: String.t()
  def session_policy_key(org_id), do: "session_policy:#{org_id}"

  @doc """
  Drop a site's cached session policy after a `SiteSessionPolicy` write.
  Cluster-wide, like `bust_branding/1`: a node that kept the old policy would
  go on honouring a timeout the admin just removed, or ignore one just set,
  and miss a "sign out everyone" for up to the TTL.
  """
  @spec bust_session_policy(Ash.UUID.t()) :: :ok
  def bust_session_policy(org_id) do
    if enabled?(), do: ClusterBust.broadcast([session_policy_key(org_id)])
    :ok
  end

  @doc """
  Cache key for a site's resolved two-step sign-in requirement (#2247) —
  `KilnCMS.Accounts.TwoFactorRequirement.policy/1`.
  """
  @spec second_factor_policy_key(Ash.UUID.t()) :: String.t()
  def second_factor_policy_key(org_id), do: "second_factor_policy:#{org_id}"

  @doc """
  Drop a site's cached two-step sign-in requirement after a
  `SiteSecondFactorPolicy` write. Cluster-wide, like `bust_session_policy/1`:
  a node that kept the old policy would go on holding people to a requirement
  the admin just lifted, or let them past one just set, for up to the TTL.
  """
  @spec bust_second_factor_policy(Ash.UUID.t()) :: :ok
  def bust_second_factor_policy(org_id) do
    if enabled?(), do: ClusterBust.broadcast([second_factor_policy_key(org_id)])
    :ok
  end

  @doc """
  Cache key for a site's security alert settings (#2245), read on every
  failed sign-in to decide whether to count it
  (`KilnCMS.Security.Alerts.charge_failed_sign_in/2`).
  """
  @spec security_alerts_key(Ash.UUID.t()) :: String.t()
  def security_alerts_key(org_id), do: "security_alerts:#{org_id}"

  @doc """
  Drop a site's cached security alert settings after a `SiteSecurityAlerts`
  write, on every node, so turning failed-sign-in alerts on or off takes
  effect at once.
  """
  @spec bust_security_alerts(Ash.UUID.t()) :: :ok
  def bust_security_alerts(org_id) do
    if enabled?(), do: ClusterBust.broadcast([security_alerts_key(org_id)])
    :ok
  end

  @doc """
  Cache key for a site's compiled admin allowlist (#2248) —
  `KilnCMS.Security.AdminAllowlist.policy/1`, read on every console and
  sign-in request.
  """
  @spec admin_allowlist_key(Ash.UUID.t()) :: String.t()
  def admin_allowlist_key(org_id), do: "admin_allowlist:#{org_id}"

  @doc """
  Cache key for a site's security posture snapshot (#2521), the detail-free
  report `GET /api/security/posture` serves. Per site AND per scope set, in a
  fixed order, so a site administrator is never served the deployment checks
  a platform administrator's call left cached for the same site.
  """
  @spec security_posture_key(Ash.UUID.t(), [atom()]) :: String.t()
  def security_posture_key(org_id, scopes) when is_binary(org_id) and is_list(scopes) do
    "security_posture:#{org_id}:" <>
      (scopes |> Enum.map(&Atom.to_string/1) |> Enum.sort() |> Enum.join("+"))
  end

  @doc """
  Key for the last admin allowlist this node read successfully for a site
  (#2248), kept for a day so a failed read can tell "the list was off" from
  "the list was on or is unknown". See `KilnCMS.Security.AdminAllowlist`.
  """
  @spec admin_allowlist_last_known_key(Ash.UUID.t()) :: String.t()
  def admin_allowlist_last_known_key(org_id), do: "admin_allowlist:last_known:#{org_id}"

  @doc """
  Remember `value` under `key` for `ttl` ms, when the cache is on. For a value
  a caller writes itself rather than through `fetch/3`'s miss path.
  """
  @spec put(String.t(), term(), pos_integer()) :: :ok
  def put(key, value, ttl) do
    if enabled?(), do: put_routed(key, value, expire: ttl)
    :ok
  end

  @doc """
  Replace the value under `key` with `fun.(current)` (`current` is `nil` when
  there is none) unless `fun` answers `:keep`, atomically per key, and give a
  written value `ttl` ms to live. For a value that must never move backwards:
  `fun` sees what is stored and declines an older one.
  """
  @spec put_unless_kept(String.t(), pos_integer(), (term() -> term() | :keep)) :: :ok
  def put_unless_kept(key, ttl, fun) when is_function(fun, 1) do
    if enabled?() do
      cache = store_for(key)
      result = Cachex.get_and_update(cache, key, &keep_or_commit(fun, &1))
      if match?({:commit, _}, result), do: Cachex.expire(cache, key, ttl)
    end

    :ok
  end

  defp keep_or_commit(fun, current) do
    case fun.(current) do
      :keep -> {:ignore, current}
      value -> {:commit, value}
    end
  end

  @doc "The value under `key`, or `nil` when there is none (or the cache is off)."
  @spec peek(String.t()) :: term() | nil
  def peek(key) do
    if enabled?() do
      case Cachex.get(store_for(key), key) do
        {:ok, value} -> value
        _error -> nil
      end
    end
  end

  @doc """
  After a `SiteAdminAllowlist` write: drop the site's compiled list on every
  node, and set its last-known copy everywhere to `last_known` — the list as
  saved, with the version it was saved at. Cluster-wide, like
  `bust_session_policy/1`: a node that kept the old list would go on admitting
  a network an admin just removed, and a node whose next read fails must not
  fall back to the list from before the change. The version is what stops a
  read that began before the save from writing the old list back afterwards
  (`KilnCMS.Security.AdminAllowlist`).
  """
  #
  # The last-known copy lives in the generation store, so a content clear or
  # an eviction cannot erase the version that keeps it from moving backwards.
  # It still travels as `broadcast_put/1`, which routes it there by prefix:
  # a node running the release before #2502 understands that message too.
  @spec bust_admin_allowlist(Ash.UUID.t(), term()) :: :ok
  def bust_admin_allowlist(org_id, last_known) do
    if enabled?() do
      ClusterBust.broadcast([admin_allowlist_key(org_id)])
      ClusterBust.broadcast_put([{admin_allowlist_last_known_key(org_id), last_known}])
    end

    :ok
  end

  @doc """
  Cache key for a site's resolved safety-field list (`KilnCMS.CMS.Severity`).
  """
  @spec safety_fields_key(Ash.UUID.t()) :: String.t()
  def safety_fields_key(org_id), do: "safety_fields:#{org_id}"

  @doc """
  Drop a site's cached safety-field list after a `SiteSafetyFields` write.
  Cluster-wide, like `bust_branding/1`: a node that kept the old list would
  stop asking for a severity on a field the admin just listed.
  """
  @spec bust_safety_fields(Ash.UUID.t()) :: :ok
  def bust_safety_fields(org_id) do
    if enabled?(), do: ClusterBust.broadcast([safety_fields_key(org_id)])
    :ok
  end

  @doc """
  Cache key for a site's delivery-`<head>` generation token (#1079).

  Folded into the public HTML ETag so a settings write that changes feed
  autodiscovery, branding, code injection, navigation, type-driven calendar
  links, or the language switcher's fallback chains moves the validator even
  when no content row changed. Without it a browser holding
  `If-None-Match` keeps a 304 body whose `<link rel="alternate">` still points
  at a feed that now 404s.
  """
  @spec head_generation_key(Ash.UUID.t()) :: String.t()
  def head_generation_key(org_id), do: "head_generation:#{org_id}"

  @doc """
  The current head-generation token for `org_id`. Stable across requests until
  `bump_head_generation/1`.

  Kept in the generation store (`generation_cache_name/0`), which no clear or
  eviction reaches (#2502). The first read on a node mints a random token and
  commits it, so a restart or a missed bump gives a site a token it has never
  served under rather than a fixed default every earlier boot also served. On
  a cluster without sticky sessions an unbumped site's nodes can therefore
  disagree, which costs a 200 where a 304 would do, never a stale 304. `"0"`
  only when the cache is off.
  """
  @spec head_generation(Ash.UUID.t()) :: String.t()
  def head_generation(org_id), do: generation(head_generation_key(org_id))

  @doc """
  Mint a new head-generation token for `org_id` and put it on every node.

  Called from the same settings writes that already bust layout-facing caches
  (`BustBranding`, `BustCodeInjection`, `BustFeedSettings`, `BustPublicMenus`,
  `BustTypeRegistry`) and from `bust_locale_fallbacks/1`, whose chains decide the language
  switcher every page renders.
  A put, not a delete: a delete would leave every node to mint its own token on
  the next read, so the cluster would disagree until each node had one.
  """
  @spec bump_head_generation(Ash.UUID.t()) :: :ok
  def bump_head_generation(org_id) do
    # `broadcast_put/1` routes the key to the generation store on both ends,
    # and a node still on the release before #2502 understands the message too,
    # so a rolling deploy does not leave old nodes on the previous token.
    if enabled?(), do: ClusterBust.broadcast_put([{head_generation_key(org_id), token()}])

    :ok
  end

  @doc """
  Cache key for one resolved public navigation tree (#1318): a menu `key` in one
  `locale`, as `KilnCMS.CMS.Menus.public_tree/3` serves it to the delivery
  header/footer.

  A **tuple**, not a joined string, because `key` is admin-typed free text —
  the feed-merge bug (`cache_keys_must_not_join_untrusted_segments`) is exactly
  what a `"menus:\#{org}:\#{key}:\#{locale}"` string would reintroduce. The
  generation token is folded into the key (the `head_generation` move) so one
  bump invalidates every menu/locale variant for the org at once: menu writes
  happen through drag-heavy editors that touch many rows, and per-key busting
  would need the menu key at hand in a `MenuItem` change, which only knows its
  `menu_id`.
  """
  @spec public_menu_key(Ash.UUID.t(), String.t(), String.t()) :: term()
  def public_menu_key(org_id, key, locale),
    do: {:public_menu, org_id, menus_generation(org_id), key, locale}

  @doc """
  The current public-menus generation token for `org_id`, folded into
  `public_menu_key/3`. Kept and first minted like `head_generation/1`, so a
  clear or an eviction of the delivery cache cannot bring back a token that
  older menu entries were cached under (#2502).
  """
  @spec menus_generation(Ash.UUID.t()) :: String.t()
  def menus_generation(org_id), do: generation(menus_generation_key(org_id))

  @doc "Storage key for the public-menus generation token (#1318)."
  @spec menus_generation_key(Ash.UUID.t()) :: String.t()
  def menus_generation_key(org_id), do: "menus_generation:#{org_id}"

  @doc """
  Mint a new public-menus generation token for `org_id` on every node, orphaning
  every cached `public_menu_key/3` entry at once. A put, not a delete, for the
  reason `bump_head_generation/1` gives.
  """
  @spec bump_menus_generation(Ash.UUID.t()) :: :ok
  def bump_menus_generation(org_id) do
    if enabled?(), do: ClusterBust.broadcast_put([{menus_generation_key(org_id), token()}])

    :ok
  end

  defp generation(key) do
    if enabled?() do
      case Cachex.get(@generation_cache, key) do
        {:ok, value} when is_binary(value) and value != "" -> value
        _ -> first_generation(key)
      end
    else
      "0"
    end
  end

  # The miss path only, so a hit stays one ETS read. `get_and_update` runs in
  # the cache's lock queue holding the key's lock, so concurrent first readers
  # on a node agree on one token. A bump's put (`put_routed/3`) queues on the
  # same lock, so it lands either before the mint, which then keeps it, or
  # after it, overwriting the minted token. Never in between.
  defp first_generation(key) do
    update = fn
      value when is_binary(value) and value != "" -> {:ignore, value}
      _missing -> {:commit, token()}
    end

    case Cachex.get_and_update(@generation_cache, key, update) do
      {_tag, value} when is_binary(value) -> value
      # Nothing could be stored: a token no response has carried yet is never
      # a stale 304, where a fixed fallback would be.
      _error -> token()
    end
  end

  defp token, do: :crypto.strong_rand_bytes(8) |> Base.encode16(case: :lower)

  @doc """
  Cache key for a site's resolved code injection (#490) — the snippet **and**
  the CSP sources that let it run, which is why the two are one cached struct.
  """
  def code_injection_key(org_id), do: "code_injection:#{org_id}"

  @doc """
  Drop a site's cached code injection after a settings save.

  Staler than branding would be: the struct carries the CSP sources as well as
  the HTML, so a stale entry serves the NEW snippet under the OLD policy — a
  blocked script and a console error rather than a visibly out-of-date page.

  Cluster-wide (#739). The documented incident response for a bad snippet is
  "delete the row", and a node-local `Cachex.del` left every *other* node
  serving that script — under its widened CSP — until the TTL expired.
  """
  @spec bust_code_injection(Ash.UUID.t()) :: :ok
  def bust_code_injection(org_id) do
    if enabled?(), do: ClusterBust.broadcast([code_injection_key(org_id)])
    :ok
  end

  @doc """
  Cache key for a site's resolved claim-checking settings (#857) — the
  `%KilnCMS.Compliance.Settings{}` its editor and publish gate are judged
  against, config layer already folded in.
  """
  def compliance_key(org_id), do: "compliance:#{org_id}"

  @doc """
  Drop a site's cached claim-checking settings after a settings save.

  Cluster-wide (#739), like branding and code injection: these hold the same
  shape of thing, and an admin who turns the publish gate off to unblock a
  release must not have it stay on wherever their next request lands.
  """
  @spec bust_compliance(Ash.UUID.t()) :: :ok
  def bust_compliance(org_id) do
    if enabled?(), do: ClusterBust.broadcast([compliance_key(org_id)])
    :ok
  end

  @doc """
  Cache key for the origins a site's own object storage serves files from
  (#1559) — added to its pages' `img-src`/`media-src` on every request, so it
  is cached rather than read per page.
  """
  @spec site_storage_hosts_key(Ash.UUID.t()) :: String.t()
  def site_storage_hosts_key(org_id), do: "site_storage_hosts:#{org_id}"

  @doc """
  Drop a site's cached storage origins after a storage profile is saved.
  Cluster-wide, like the other per-site settings: a node that kept the old list
  would block the site's new images until the TTL ran out.
  """
  @spec bust_site_storage_hosts(Ash.UUID.t()) :: :ok
  def bust_site_storage_hosts(org_id) do
    if enabled?(), do: ClusterBust.broadcast([site_storage_hosts_key(org_id)])
    :ok
  end

  @doc """
  Cache key for a site's own human-verification mode, provider and site key
  (#2505, `KilnCMS.Challenge.SiteSettings`) — read by every page that draws a
  form asking for a check. Never the secret.
  """
  @spec site_challenge_key(Ash.UUID.t()) :: String.t()
  def site_challenge_key(org_id), do: "site_challenge:#{org_id}"

  @doc """
  Drop a site's cached human-verification settings after a save. Cluster-wide,
  like the other per-site settings: a node that kept them would draw a widget
  with keys the site has replaced.
  """
  @spec bust_site_challenge(Ash.UUID.t()) :: :ok
  def bust_site_challenge(org_id) do
    if enabled?(), do: ClusterBust.broadcast([site_challenge_key(org_id)])
    :ok
  end

  @doc """
  Cache key for a site's generated sitemap XML (shared with the sitemap
  controller). Per-org (epic #336): each organization serves its own sitemap of
  its own published URLs.
  """
  def sitemap_key(org_id), do: "sitemap:#{org_id}:xml"

  @doc """
  Cache key for a site's Google News sitemap (#2045,
  `KilnCMSWeb.NewsSitemapController`). Per-org, and dropped with the sitemap by
  `bust_sitemap/1`.
  """
  def news_sitemap_key(org_id), do: "news_sitemap:#{org_id}:xml"

  @doc """
  Cache key for a site's running content experiments (#499).

  On the delivery hot path for **every** page: a site with no experiments must
  not pay a query per request to find that out. Held as one entry per site
  rather than one per document, because the set is small by construction — an
  experiment costs its page the shared cache, so nobody runs many at once.
  """
  @spec experiments_key(Ash.UUID.t()) :: String.t()
  def experiments_key(org_id), do: "experiments:running:#{org_id}"

  @doc """
  Cache key for a site's funnel targets — each funnel's final step (#1010).

  Separate from `experiments_key/1` because the two are invalidated by different
  writes: a funnel edit must move a `:funnel_completion` goal without touching
  the experiment, which is the whole point of naming a funnel rather than a
  document.
  """
  @spec funnel_targets_key(Ash.UUID.t()) :: String.t()
  def funnel_targets_key(org_id), do: "experiments:funnel_targets:#{org_id}"

  @doc "Drop a site's cached funnel targets. Called from every funnel/step write."
  @spec bust_funnel_targets(Ash.UUID.t()) :: :ok
  def bust_funnel_targets(org_id) do
    # Cluster-wide for the same reason as `bust_experiments/1` (#1113), and one
    # more of its own: the whole point of a funnel goal is that editing the
    # funnel moves the goal (#1010). A node that has not seen the edit keeps
    # converting on the PREVIOUS last step, so the same visit counts on one node
    # and not another.
    if enabled?(), do: ClusterBust.broadcast([funnel_targets_key(org_id)])
    :ok
  end

  @doc "Cache key for a site's configured social accounts (#497)."
  @spec social_accounts_key(Ash.UUID.t()) :: String.t()
  def social_accounts_key(org_id), do: "social:accounts:#{org_id}"

  @doc """
  Drop a site's cached social-account set.

  Called from every account write, for the same reason experiments bust on
  every write: an admin who enables an account expects the next publish to
  announce, not the one after the TTL expires.
  """
  @spec bust_social_accounts(Ash.UUID.t()) :: :ok
  def bust_social_accounts(org_id) do
    if enabled?(), do: FillGuard.bust(@cache, [social_accounts_key(org_id)])
    :ok
  end

  @doc """
  Drop a site's cached running-experiment set.

  Called from every experiment and variant write. The TTL is a backstop, not the
  freshness signal — an editor who starts an experiment expects it live on the
  next request, not within five minutes.
  """
  @spec bust_experiments(Ash.UUID.t()) :: :ok
  def bust_experiments(org_id) do
    # Cluster-wide, like `bust_branding/1` and for the reason stated there
    # (#1113). A node-local `Cachex.del` left every OTHER node splitting traffic
    # on a concluded experiment for up to the TTL — and, since #1008, reporting
    # its health from a stale row: node A says the experiment is over, node B
    # says it cannot convert. Two nodes disagreeing intermittently is the
    # hardest shape of this bug to report.
    if enabled?(), do: ClusterBust.broadcast([experiments_key(org_id)])
    :ok
  end

  @doc """
  Drop a site's cached sitemap XML so a new publish/unpublish is reflected on the
  next request rather than waiting out the sitemap's TTL. Per-record `bust/3`
  doesn't touch this key, so publish hooks call it explicitly.

  The Google News sitemap (#2045) goes with it: it lists a subset of the same
  URLs, so every caller that drops one has to drop both.
  """
  @spec bust_sitemap(Ash.UUID.t()) :: :ok
  def bust_sitemap(org_id) do
    if enabled?(), do: FillGuard.bust(@cache, sitemap_keys(org_id))

    :ok
  end

  defp sitemap_keys(org_id), do: [sitemap_key(org_id), news_sitemap_key(org_id)]

  @doc "Cache key for a site's generated `llms.txt` (shared with the llms controller)."
  def llms_key(org_id), do: "llms:#{org_id}:txt"

  @doc """
  Drop a site's cached `llms.txt` so a publish/unpublish is reflected on the next
  request rather than waiting out its TTL. Like the sitemap, this aggregate key
  isn't touched by per-record `bust/3`, so publish hooks call it explicitly.
  """
  @spec bust_llms(Ash.UUID.t()) :: :ok
  def bust_llms(org_id) do
    if enabled?(), do: FillGuard.bust(@cache, [llms_key(org_id)])
    :ok
  end

  @doc """
  Cache key for a site's resolved `security.txt` settings (#1873,
  `KilnCMS.SecurityTxt.resolve/1`). Per-org.
  """
  @spec security_txt_key(Ash.UUID.t()) :: String.t()
  def security_txt_key(org_id), do: "security_txt:#{org_id}"

  @doc """
  Drop a site's cached `security.txt` settings on every node, after a
  `SiteSecurityTxt` write (`Changes.BustSecurityTxt`). Cluster-wide like
  `bust_branding/1`: a changed security contact should not keep being served
  by the nodes that did not take the write.
  """
  @spec bust_security_txt(Ash.UUID.t()) :: :ok
  def bust_security_txt(org_id) do
    if enabled?(), do: ClusterBust.broadcast([security_txt_key(org_id)])
    :ok
  end

  @doc """
  Cache key for a site's resolved robots.txt settings (#2469,
  `KilnCMS.RobotsTxt.resolve/1`). Per-org.
  """
  @spec robots_txt_key(Ash.UUID.t()) :: String.t()
  def robots_txt_key(org_id), do: "robots_txt:#{org_id}"

  @doc """
  Drop a site's cached robots.txt settings on every node, after a
  `SiteRobots` write (`Changes.BustRobotsTxt`). Cluster-wide like
  `bust_security_txt/1`: a crawler asking another node should not keep being
  told the old rules.
  """
  @spec bust_robots_txt(Ash.UUID.t()) :: :ok
  def bust_robots_txt(org_id) do
    if enabled?(), do: ClusterBust.broadcast([robots_txt_key(org_id)])
    :ok
  end

  @doc """
  Cache key for a site's stored bot budgets (#2243, `KilnCMS.BotBudgets`):
  the `SiteBotBudgets` columns as a map, before the operator clamp.
  """
  @spec bot_budgets_key(Ash.UUID.t()) :: String.t()
  def bot_budgets_key(org_id), do: "bot_budgets:#{org_id}"

  @doc """
  Drop a site's cached bot budgets on every node after a `SiteBotBudgets`
  write (`Changes.BustBotBudgets`). Cluster-wide like `bust_branding/1`: the
  delivery limiter runs on every node, and one that kept the old values would
  keep throttling a class by them until the TTL.
  """
  @spec bust_bot_budgets(Ash.UUID.t()) :: :ok
  def bust_bot_budgets(org_id) do
    if enabled?(),
      do: ClusterBust.broadcast([bot_budgets_key(org_id), bot_budgets_recent_key(org_id)])

    :ok
  end

  @doc """
  Cache key for the short-lived answer in front of `bot_budgets_key/1`
  (`KilnCMS.BotBudgets`): the stored values, or the mark that the row could not
  be read, so an outage costs one read per org per interval rather than one
  per request. Busted with `bust_bot_budgets/1`.
  """
  @spec bot_budgets_recent_key(Ash.UUID.t()) :: String.t()
  def bot_budgets_recent_key(org_id), do: "bot_budgets:recent:#{org_id}"

  @doc """
  Cache key for a generated feed (#486).

  `type` is the content-type name for a per-type feed (`/blog/feed.xml`) or
  `nil` for the site-wide one; `format` is `:atom`, `:json` or `:ics`. Per-org,
  like every other aggregate key here.

  The calendar routes (#480) narrow `type` further — `"gigs/tag/jazz"` for a
  tag-scoped calendar — and the segment feeds (#720) do the same:
  `"post/category/news"`, `"post/tag/jazz"`, `"post/locale/fr"`.

  `bust_feeds/3` does not enumerate the **taxonomy** ones, and that is not an
  omission: computing which of them a record belongs to needs that record's tags
  and category, and the bust runs in an `after_action` — a relationship load
  there is a database read inside the publish transaction, which can abort it and
  lose the publish outright (#660). So it drops the keys anyone is actually
  subscribed to, immediately, and lets the five-minute TTL reclaim the segments.

  The **locale** is not in that bargain, and treating it as though it were was a
  bug: `record.locale` is a plain attribute already on the struct the bust
  receives, so it costs no read, no query and no transaction risk. Without it a
  French publish never invalidated `/fr/feed.xml` — leaving the one reader the
  locale feeds exist for as the only one whose feed went stale.
  """
  @spec feed_key(Ash.UUID.t(), String.t() | nil, :atom | :json | :ics) :: String.t()
  def feed_key(org_id, type, format),
    do: feed_key_prefix(org_id) <> "#{type || "all"}:#{format}"

  # The one place the shape of a feed key's org segment is written. `bust_all_feeds/1`
  # matches on it, and a hand-copied `"feed:#{org_id}:"` there would go on
  # compiling — and silently match nothing — the day this gains a version
  # segment or moves the id. That is the same split-brain the note above warns
  # about for `feed_names/2` vs `FeedController.cache_scope/2`, and here it
  # would fail in the direction that keeps serving full article bodies.
  defp feed_key_prefix(org_id), do: "feed:#{org_id}:"

  @doc """
  Drop the feeds a write to `type` affects: that type's own, the site-wide ones
  it appears in, and — when `locale` is given — the same two for that locale.

  Takes the type rather than enumerating every syndicated type, for the reason
  `bust/3` does: the caller knows which record changed, and a dynamic type's
  name is not derivable from an org id. A type that was *removed* from
  syndication leaves its own stale key behind, which the TTL reclaims — the
  site-wide feeds, which are the ones anyone is actually subscribed to, drop
  immediately.

  `locale` is the written record's own, and defaults to `nil` for a caller that
  has no locale axis (the calendars). Passing the default locale is harmless: its
  feeds are keyed without a locale segment, so the two spellings collapse.
  """
  @spec bust_feeds(Ash.UUID.t(), String.t() | atom() | nil, String.t() | nil) :: :ok
  def bust_feeds(org_id, type, locale \\ nil) do
    if enabled?(), do: FillGuard.bust(@cache, feed_keys(org_id, type, locale))

    :ok
  end

  defp feed_keys(org_id, type, locale) do
    for name <- feed_names(type, locale),
        # `:ics` rides along (#480): a published event must appear in a
        # subscribed calendar on the same hook that refreshes the feeds.
        format <- [:atom, :json, :ics],
        do: feed_key(org_id, name, format)
  end

  @doc """
  `bust_sitemap/1`, `bust_llms/1` and `bust_feeds/3` together, on every node,
  in one `KilnCMS.Cache.ClusterBust.broadcast/1`.

  For a content write (`KilnCMS.CMS.Changes.BustContentCache`): a page that
  was unpublished, trashed or gated has to leave every node's sitemaps,
  `llms.txt` and feeds, not only the writing node's. One message rather than
  three, so a write adds one entry to the `ClusterBust` queue, not three.
  """
  @spec bust_listings_everywhere(Ash.UUID.t(), String.t() | atom() | nil, String.t() | nil) ::
          :ok
  def bust_listings_everywhere(org_id, type, locale) do
    if enabled?() do
      ClusterBust.broadcast(
        sitemap_keys(org_id) ++ [llms_key(org_id)] ++ feed_keys(org_id, type, locale)
      )
    end

    :ok
  end

  @doc """
  Drop **every** cached feed document for one org, across types, scopes and
  formats (#719).

  The blunt counterpart to `bust_feeds/3`, for a write that names no record and
  no type: a change to the org's syndication policy decides what is *in* every
  feed body at once. It walks the keyspace rather than enumerating types,
  because the set of types a stale key was written for is exactly what the
  policy change may have altered — and the taxonomy scopes `bust_feeds/3`
  deliberately leaves to the TTL are in here too.

  That walk is the reason its callers run it **after** the write transaction,
  never in an `after_action`: this is the only `Cachex.keys/1` in the codebase,
  it materializes the whole (bounded) keyspace, and none of it should happen
  with a Postgres transaction open. It also must not run before COMMIT for a
  correctness reason — see `KilnCMS.CMS.Changes.BustFeedSettings`.

  A failure to enumerate is logged rather than swallowed. Silently not busting
  here means a feed keeps serving whatever the previous policy allowed, while
  the admin is told the save succeeded.

  **Cluster-wide** (#1078), like `bust_feed_policy/1`. The two halves of a
  syndication change have to travel together: turning full content off dropped
  the *policy* on every node but only the writing node's cached feed **bodies**,
  so roughly half of a two-node deployment went on serving complete article text
  — rendered under the old policy — for the whole five-minute TTL.

  It could not ride `ClusterBust.broadcast/1`, which takes a list of keys: the
  keys matching this prefix differ per node, and a node that never served
  `/blog/category/news/feed.xml` has no such key for the writer to name. So it
  goes as an *intent* (`ClusterBust.broadcast_prefix/1`) and each node runs its
  own scan.
  """
  @spec bust_all_feeds(Ash.UUID.t()) :: :ok
  def bust_all_feeds(org_id) do
    if enabled?(), do: ClusterBust.broadcast_prefix(feed_key_prefix(org_id))
    :ok
  end

  @doc """
  Drop every cached key starting with `prefix`, on **this node**.

  Public only because `KilnCMS.Cache.ClusterBust` runs it on both ends of
  `broadcast_prefix/1`; every writer should go through that, so the bust
  reaches the rest of the cluster too. The keyspace walk is bounded but real —
  see `bust_all_feeds/1` for why no caller may do this before COMMIT.

  Goes through `FillGuard.bust_prefix/2`, so a fill in flight for a matching
  key cannot store what it read before the write (#3431). `prefix` must end
  in `:`; anything else raises `ArgumentError`.
  """
  @spec drop_prefix(String.t()) :: :ok
  def drop_prefix(prefix) when is_binary(prefix), do: FillGuard.bust_prefix(@cache, prefix)

  @doc """
  Cache key for a site's resolved feed syndication policy (#719) — which types
  syndicate and which carry their full body, with the operator-level
  `config :kiln_cms, :feeds` already folded in. Per-org: the whole point of the
  key is that two tenants on one deployment resolve it differently.
  """
  @spec feed_policy_key(Ash.UUID.t()) :: String.t()
  def feed_policy_key(org_id), do: "feed_policy:#{org_id}"

  @doc """
  Cache key for a site's resolved locale fallback chains
  (`KilnCMS.I18n.Fallback`) — the `SiteLocaleSettings` row with the operator
  config folded in. Per-org.
  """
  @spec locale_fallbacks_key(Ash.UUID.t()) :: String.t()
  def locale_fallbacks_key(org_id), do: "locale_fallbacks:#{org_id}"

  @doc """
  Drop everything a site's fallback chains decide, on every node, after a
  `SiteLocaleSettings` write (`Changes.BustLocaleSettings`).

  That is more than the chains: both cached published shapes hold the *result*
  of a chain walk under the requested locale's key (see `bust/3`), so the org's
  published records and payloads go too, by prefix — a chain change names no
  record, so there is nothing narrower to aim at. Navigation trees move by
  their generation token. Fired artifact bodies are keyed by record id and are
  unaffected: a chain changes *which* record is served, never a record's body.

  The head generation moves too (#2765): the language switcher on every page is
  built from the chains at render time, so a page whose payload is unchanged
  still renders different links, and its ETag must not validate the old ones.
  """
  @spec bust_locale_fallbacks(Ash.UUID.t()) :: :ok
  def bust_locale_fallbacks(org_id) do
    if enabled?() do
      ClusterBust.broadcast([locale_fallbacks_key(org_id)])

      for shape <- @shapes do
        ClusterBust.broadcast_prefix("published:#{shape}:#{org_id}:")
      end

      bump_menus_generation(org_id)
      bump_head_generation(org_id)
    end

    :ok
  end

  @doc """
  Cache key for a site's resolved list of syndicating content types (#719).

  Separate from `feed_policy_key/1` because it folds in the content-type
  registry as well as the policy, so a `TypeDefinition` write invalidates it and
  a `FeedSettings` write invalidates both. Cached for the reason
  `calendar_types_key/1` is: `KilnCMSWeb.FeedController` resolves it *before*
  the response cache is consulted, so an uncached answer costs a registry walk
  on every feed request including hits and 404s.
  """
  @spec syndicated_types_key(Ash.UUID.t()) :: String.t()
  def syndicated_types_key(org_id), do: "content_types:syndicated:#{org_id}"

  @doc """
  Drop a site's cached syndication policy after a settings save. Called by
  `Changes.BustFeedSettings`, alongside `bust_all_feeds/1` — the policy decides
  the contents of the documents, so leaving those cached would hide the save for
  the whole TTL.
  """
  @spec bust_feed_policy(Ash.UUID.t()) :: :ok
  def bust_feed_policy(org_id) do
    # Cluster-wide (#739), for the reason code injection is: the policy decides
    # whether a site's complete article bodies go out to every anonymous
    # subscriber, and on a multi-node deployment an admin who turns that off
    # would otherwise watch roughly half of all fetches keep serving full text
    # until the TTL — with no way to tell whether the switch worked.
    #
    # The derived type list rides along: it is a function of the policy, so it
    # can never outlive it.
    if enabled?(),
      do: ClusterBust.broadcast([feed_policy_key(org_id), syndicated_types_key(org_id)])

    :ok
  end

  # `nil` (site-wide) and the type, each in the default locale and — when the
  # record was written in another — that locale too. The segment mirrors
  # `KilnCMSWeb.FeedController.cache_scope/2` exactly; the two have to agree or
  # this drops keys nothing reads.
  defp feed_names(type, locale) do
    scopes = Enum.uniq([nil, type && to_string(type)])

    scopes ++ Enum.reject(Enum.map(scopes, &localized(&1, locale)), &is_nil/1)
  end

  # `nil` for the default locale, or for a caller with no locale axis at all —
  # those feeds are keyed without a locale segment, so the two spellings are one
  # key and the `Enum.uniq` above collapses them.
  defp localized(scope, locale) when is_binary(locale) do
    if locale == KilnCMS.I18n.default_locale() do
      nil
    else
      segment = "locale/" <> URI.encode(locale, &URI.char_unreserved?/1)
      if scope, do: "#{scope}/#{segment}", else: segment
    end
  end

  defp localized(_scope, _locale), do: nil

  @doc """
  Drop a site's cached delivery payloads on every node, after a form or
  form-field write (`KilnCMS.CMS.Changes.BustFormCache`, #2249).

  The payload is the one shape that embeds forms (the controller enriches its
  `:form` blocks), and a form names no page, so the site's payloads go by
  prefix. Records, other sites and the fired-artifact cache are left alone. `nil` (a write whose site could not be read) drops
  every site's payloads.
  """
  @spec bust_form_payloads(Ash.UUID.t() | nil) :: :ok
  def bust_form_payloads(org_id), do: bust_payloads(org_id)

  @doc """
  Drop a site's cached delivery payloads on every node, by prefix, for a write
  whose result is embedded in pages it cannot name (#2765): a category rename
  (`KilnCMS.CMS.Changes.BustTaxonomyPayloads`; a tag rename drops nothing), an
  author's display name (`KilnCMS.Accounts.Changes.BustAuthorPayloads`). The next build of each
  payload hashes differently, which is what moves the page's ETag.

  `nil` drops every site's payloads: a user's name is shown on every site they
  author for. Records, other shapes and the fired-artifact cache are left alone.
  """
  @spec bust_payloads(Ash.UUID.t() | nil) :: :ok
  def bust_payloads(org_id) do
    if enabled?() do
      ClusterBust.broadcast_prefix(
        if org_id, do: "published:payload:#{org_id}:", else: "published:payload:"
      )
    end

    :ok
  end

  @doc """
  Drop all cached published content. The blunt fallback for writes whose blast
  radius isn't a single `{type, slug}` (e.g. a media-item edit that may be
  referenced by any number of pages); prefer `bust/2` where the affected record
  is known.

  The generation tokens and last-known allowlists are not in this instance
  (`generation_cache_name/0`), so this leaves them where they are (#2502).

  A fill in flight when it runs stores nothing (`FillGuard.clear/1`, #3431).
  """
  @spec bust_published() :: :ok
  def bust_published do
    if enabled?(), do: FillGuard.clear(@cache)
    :ok
  end

  @doc """
  Drop **every** delivery cache on **every** node: this instance and the
  fired-artifact cache (`KilnCMS.Firing.Cache`), then a cluster-wide clear
  (#1138 / #483). The operator-facing purge behind `mix kiln.cache.flush` and
  the admin button.

  Both instances feed delivery, so clearing one and not the other leaves the
  site serving half-stale — the published-record lookups repopulate from the
  database while the fired bodies keep whatever they had. Nothing on a write
  path should call this: writes invalidate precisely, and a full flush means
  every subsequent request re-reads the database until the caches warm again.

  It exists for the states precise invalidation cannot reach — a config change,
  a template deploy, an external data source feeding a custom block — where the
  alternative was an IEx shell on production. Those are exactly the cases where
  being node-local defeated the escape hatch (#1138), so this clears locally
  then notifies every other node via `ClusterBust` (`{:bust_all, origin}`).
  Prefer `ClusterBust.broadcast_clear/0` when you do not need the drop counts.
  `bust_published/0` stays node-local on purpose: its callers include a path
  that fires on every media download.

  Like `bust_published/0`, it leaves the generation store alone (#2502), so
  a flush never moves a site's head-generation token back to one browsers
  already hold an ETag for.

  Returns the number of entries dropped **on this node** (the one that served
  the purge), for the operator to see that something happened. Other nodes are
  cleared too; their counts are not summed here. A disabled cache reports `0`
  rather than failing.
  """
  @spec flush_delivery() :: %{published: non_neg_integer(), artifacts: non_neg_integer()}
  def flush_delivery do
    # Clear and count this node first, then ask every other node to do the same.
    # Counts are deliberately this node's, not a cluster sum (#1138).
    dropped = %{published: clear_published(), artifacts: KilnCMS.Firing.Cache.clear()}
    if enabled?(), do: ClusterBust.notify_clear()
    dropped
  end

  defp clear_published do
    if enabled?(), do: FillGuard.clear(@cache), else: 0
  end

  defp key(shape, org_id, type, slug, locale) when shape in @shapes,
    do: "published:#{shape}:#{org_id}:#{type}:#{locale}:#{slug}"

  # True inside `Repo.transaction/2` and `Repo.checkout/2`, where a fallback on
  # the courier would need a second connection (moduledoc).
  defp holding_connection?, do: KilnCMS.Repo.checked_out?()

  defp enabled? do
    :kiln_cms |> Application.get_env(__MODULE__, []) |> Keyword.get(:enabled, true)
  end
end
