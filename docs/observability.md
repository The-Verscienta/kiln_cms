# Observability: editor telemetry & performance profiling

KilnCMS instruments the **editor hot path** with `:telemetry` so the actions that
matter for authoring latency — save, autosave, and the publish workflow — can be
profiled live in LiveDashboard (development) or, with the opt-in exporter
turned on, scraped into Prometheus/Grafana. This is the
Phase 6 "Performance profiling and editor Telemetry" work (issue #41).

## Events

All editor events share the `[:kiln_cms, :editor, …]` prefix and are emitted by
[`KilnCMSWeb.EditorTelemetry`](../lib/kiln_cms_web/editor_telemetry.ex), which
wraps the underlying Ash submit/transition with a timing span.

| Event                              | Fired by                              | Metadata |
|------------------------------------|---------------------------------------|----------|
| `[:kiln_cms, :editor, :save]`      | explicit **Save** button              | `kind`, `result` |
| `[:kiln_cms, :editor, :autosave]`  | debounced draft autosave              | `kind`, `result` |
| `[:kiln_cms, :editor, :publish]`   | **publish** workflow transition       | `kind`, `result` |
| `[:kiln_cms, :editor, :workflow]`  | submit / return / unpublish / archive | `kind`, `action`, `result` |

**Measurements** on every event:

- `:duration` — wall-clock of the persisted change in `System.monotonic_time/0`
  native units (rendered as milliseconds by the metrics below).
- `:count` — always `1`, for event counters.

**Metadata:**

- `:kind` — the content type (`:page`, `:post`, or any type generated with
  `mix kiln.gen.content`).
- `:action` — the workflow verb (only on `:workflow` events).
- `:result` — `:ok` or `:error`, derived from the action's return tuple, so you
  can split success from failure latency and alert on error rate.

## Content-view events

Public content delivery emits one event per recorded page view, so an external
sink can graph read traffic without polling the analytics tables (issue #45).

| Event                              | Fired by                                      | Measurements | Metadata |
|------------------------------------|-----------------------------------------------|--------------|----------|
| `[:kiln_cms, :analytics, :view]`   | `ContentController.track_view/3` on delivery  | `count`      | `type`, `content_id` |

- `:type` — the content type as a string (`"page"`, `"post"`, …).
- `:content_id` — the viewed record's id.

**Metadata is not the same as tag cardinality.** `content_id` is deliberately
*not* a tag on the metric below: one Prometheus series per content item grows
without bound. Keep high-cardinality values in metadata (where a handler can use
them) and tag only low-cardinality dimensions. `org_id` is omitted from this
event entirely — metadata can reach Sentry/OTLP exporters, the same reasoning
that scrubs recipient addresses in [`KilnCMS.Mail`](../lib/kiln_cms/mail.ex).

The event is emitted **before** the database write is dispatched, and the write
is a best-effort supervised task that is shed under load. So this counter tracks
real traffic while the stored counters track what the database absorbed; a
sustained gap between them is a backpressure signal, not a bug.

Useful Grafana panel: `sum(rate(kiln_cms_analytics_view_count[5m])) by (type)`.

Referrer attribution, funnels and CSV/JSON export are built (#618–#622), but
not on this event: they read the stored analytics tables, not the telemetry
stream. Referrer attribution is off by default (`KILN_ANALYTICS_REFERRERS`).
See [`advanced-analytics-plan.md`](./advanced-analytics-plan.md).

## Blocked addresses

`kiln_cms.ip_block.refused.count` counts requests and socket connects refused by
a site's IP block list ([ip-blocking.md](ip-blocking.md), #2242). It is tagged by
`surface`: `http`, `live`, `gql`, `collab` or `bridge`, and by the matched rule's
`source`: `admin` for a rule an admin added, `scanner_guard` for one the
[scanner guard](ip-blocking.md#block-scanners-automatically) added (#3499). A
guard rule created before #2810 added the column reads as `admin`. The address is deliberately
not a tag, a metadata field or a log line, so the counter says that blocking is
happening and where, not who. It counts every refusal, by an admin's rule or a
temporary one the scanner guard added; the security log's `ip_block_refused`
events are sampled from them (one per client network per site per 15 minutes),
and only the ones by an admin's rule raise the `blocked_ip` alert (#2810; see
[Security alerts](security-alerts.md#blocked-addresses-raise-one-alert-per-window)). The underlying telemetry event is
`[:kiln_cms, :ip_block, :refused]` (measurement `count`, metadata `surface` and
`source`).

Useful Grafana panel: `sum(rate(kiln_cms_ip_block_refused_count[5m])) by (surface)`.
To watch an automatically blocked address that keeps trying, which raises no
alert, split by `source`:
`sum(rate(kiln_cms_ip_block_refused_count[5m])) by (source)`.

`kiln_cms.scanner_guard.blocked.count` counts addresses the scanner guard
blocked by itself ([ip-blocking.md](ip-blocking.md#block-scanners-automatically),
#2253), tagged `reason`: `miss_threshold` or `bait_path`. The underlying event is
`[:kiln_cms, :scanner_guard, :blocked]` (measurement `count`, metadata `reason`).
The address is not a tag. A block that is skipped (rule cap, database fault) logs a
warning, `ScannerGuard: block skipped, ...`, without an address.

A rise in the refused counter right after you add a rule is expected. A rise on `http` with no rule
change, or a rule that suddenly matches everyone (a proxy not declared in
`TRUSTED_PROXIES`), is worth a look.

A sudden rise of `kiln_cms.admin_allowlist.refused.count` or of
`api_key_network_refused` events that all name one address, a proxy's, means
Kiln can't tell who the visitors are. The application log usually says why, once
per node. The exception is a listed proxy that sends no forwarding header at all,
which looks like a health check. The lines and what to do about each are in
[Checking what Kiln sees](deploy-platforms.md#checking-what-kiln-sees).

## Cache fills discarded after a bust

The IP block list, the host cache (`KilnCMS.Cache.Hosts`) and, since #3431,
the content cache (`KilnCMS.Cache`: published content and the site settings
read through it) store a lookup only if no bust of its key, a prefix of it or
the whole cache ran while it was reading (#2972, `KilnCMS.Cache.FillGuard`).
So a page or a site setting read while a save was committing is no longer
cached with the old value. Two counters report on that guard, both tagged
`cache` (`kiln_cms_ip_blocklist_cache`, `kiln_cms_host_cache` or
`kiln_cms_content_cache`) and `reason`:

| Metric | `reason` | Counts |
|--------|----------|--------|
| `kiln_cms.cache.fill_discarded.count` | `busted`, `too_old` | Lookups answered but not stored: a rule or a site's host changed while they ran (`busted`), or they ran longer than five minutes (`too_old`). Harmless; the next request reads again. |
| `kiln_cms.cache.bust_unmarked.count` | `mark_failed`, `queue_unavailable` | Busts that deleted the entry but could not record that they ran, because the mark store or the cache's lock queue was down. A lookup already in flight on that node may still store the old value, which then lasts until its TTL: one minute for block rules and unknown hosts, five for a resolved host, an hour for published content, and the setting's own TTL for a site setting in the content cache (five minutes for most, such as branding, code injection and feeds; 60 seconds for a few). |

The underlying events are `[:kiln_cms, :cache, :fill_discarded]` and
`[:kiln_cms, :cache, :bust_unmarked]` (measurement `count`, metadata `cache`
and `reason`). Each unmarked bust also logs a warning,
`FillGuard: a bust of :kiln_cms_host_cache deleted but left no mark (mark_failed)`.
A steady `busted` rate tracks how often rules, hosts, content and settings
change; any `bust_unmarked` is worth a look at the node's cache processes.

The guard works on the node it runs on. Each bust counts once per node: the
node that did the write doesn't act on its own cluster message (#3695). A bust
reaches the other nodes where the cache sends it through
`KilnCMS.Cache.ClusterBust`: a site's settings, and since 1.15.0 a publish, an
unpublish or another change to published content. A re-fire wave or an
automation rule clears a page on its own node only, and the others serve their
copy until its TTL. The content cache's
lookups are still counted by `kiln_cms.cache.content.count`, tagged `result`
`hit`, `miss`, `coalesced` or `error`; a discarded fill counts as a `miss` or
`coalesced` there and as `busted` here.

## Admin allowlist refusals

`kiln_cms.admin_allowlist.refused.count` counts requests, LiveView joins and
collaboration connects refused by a site's
[admin allowlist](admin-allowlist.md) (#2248). It is tagged `surface` (`http`,
`api`, `live` or `collab`) and `reason`: `not_listed` (the address is not on
the list) or `unavailable` (the list could not be read, so the gate failed
closed). The address is not a tag. The underlying telemetry event is
`[:kiln_cms, :admin_allowlist, :refused]` (measurement `count`, metadata
`surface` and `reason`).

Useful Grafana panel:
`sum(rate(kiln_cms_admin_allowlist_refused_count[5m])) by (surface, reason)`.

Any sustained `reason="unavailable"` is worth an alert: the console and sign-in
are answering `503` on that site. A burst of `not_listed` right after a save is
someone on a network the list no longer covers; one with no change to the list
can be an admin whose address changed, or a proxy that stopped being trusted.

## Sign-in unlock requests

A request for a [sign-in unlock link](account-administration.md#lift-a-sign-in-pause-by-email)
(#2250) is answered at once and handed to a task under its own supervisor,
`KilnCMS.Accounts.SignInUnlock.TaskSupervisor`, which runs at most 20 at a
time. A headless password-reset or magic-link request
(`POST /api/auth/recovery`, #2511) is handed off the same way, to
`KilnCMS.Accounts.RecoveryRequest.TaskSupervisor` (also 20, shared by those
two kinds), so they cannot crowd out unlock requests; a headless unlock request
goes through the unlock supervisor like the browser form. When a supervisor is full, or
restarting, the request is dropped: the person was already shown the usual
answer (or the API's `202`) and can ask again. Each drop emits a telemetry
event, and each supervisor logs a warning at most once a minute:

| Event | Prometheus counter | Metadata |
|-------|--------------------|----------|
| `[:kiln_cms, :accounts, :sign_in_unlock_shed]` | `kiln_cms_accounts_sign_in_unlock_shed_count` | none |
| `[:kiln_cms, :accounts, :recovery_request_shed]` | `kiln_cms_accounts_recovery_request_shed_count` | `kind`: `password_reset` or `magic_link` |

The measurement is `count`, always `1`. Neither carries an address. The log
lines are:

```text
Dropped a sign-in unlock request: the unlock task supervisor is full. Further drops are not logged for a minute.
Dropped a headless recovery request: the recovery task supervisor is full. Further drops are not logged for a minute.
```

Useful Grafana panel:
`sum(rate(kiln_cms_accounts_sign_in_unlock_shed_count[5m]))` beside
`sum(rate(kiln_cms_accounts_recovery_request_shed_count[5m])) by (kind)`.

Each task looks up one account and sends at most one mail, so a supervisor
fills only under a flood of requests to `/sign-in/unlock` or
`/api/auth/recovery`, which the per-IP `:auth` limit (40 a minute) already
slows. Any sustained non-zero rate is worth an alert: it means a flood from
many addresses, or tasks running slowly because the database is; check both
before anything else.

## Mail withheld from anonymous requests

Two mails go to an address a visitor without an account types in: the
newsletter's confirmation link and a form's autoresponder. Each has a budget
per address and hourly ceilings per site and for the deployment
(`KILN_ANONYMOUS_MAIL_SITE_HOURLY`, `KILN_ANONYMOUS_MAIL_INSTANCE_HOURLY`,
`KILN_NEWSLETTER_CONFIRM_ADDRESS_DAILY`; see
[environment variables](environment-variables.md#mail-a-visitor-can-make-kiln-send)).
A mail past any of them is withheld without telling the visitor or the
editor, so these signals are the only way to see it:

| Event | Measurement | Metadata |
|-------|-------------|----------|
| `[:kiln_cms, :anonymous_mail, :withheld]` | `count`, always `1` | `purpose`: `:newsletter` or `:form_autoresponder`; `scope`: `:address` (the address's own budget), `:site` or `:instance` (the hourly ceilings) |

The event never carries the address or the site. It is emitted once per
withheld mail and is not exported to Prometheus; attach a handler with
`:telemetry.attach/4` to count it.

A full ceiling also logs a warning that names the site and the limit, at most
once a minute per node for each purpose and scope:

```text
Withheld a newsletter confirmation mail from site 0c4d6e2a-8b7f-4a19-b3e5-71f2c9d0a6b4: the per-site ceiling of 300 an hour is reached. Further mail of this kind is withheld until the hour turns; this is logged at most once a minute.
```

An address over its own budget is logged without the address: at `info`
inside the ten-minute window, at `warning` once a day's budget is spent
("Withheld a newsletter confirmation mail: …", "Withheld a form autoresponder:
…").

A `:site` or `:instance` refusal means a real reader may not be getting their
link until the clock hour turns. If the site's own traffic explains it, raise
the ceiling; if not, the sign-ups or submissions are worth a look at the
request log.

## Sessions refused for held accounts

After a database restore, staff accounts are held until a platform admin
approves them
([Approve accounts held after a restore](account-administration.md#approve-accounts-held-after-a-restore)).
Every sign-in door refuses a held account before it mints a session. Under
them is one backstop: storing a session token (`Token.:store_token`) refuses
one for a held account. Each refusal there emits
`[:kiln_cms, :accounts, :restore_hold, :token_refused]`, with no measurements
and one metadata key, `purpose`: `"user"` (a session, or a password-reset
token, which AshAuthentication mints with the same purpose) or
`"remember_me"`. No subject and no address.

The event is not in `KilnCMSWeb.Telemetry.metrics/0`; attach a `:telemetry`
handler to count it. **Any occurrence is worth an alert.** The sign-in still
fails, so nobody got in, but it means a door that should have refused the
held account first did not, most likely a sign-in path that doesn't know
about holds. Report it with the time and `purpose`.

A second event, `[:kiln_cms, :accounts, :restore_hold, :timing_pad]` (no
measurements, no metadata), fires each time a password sign-in for a held
account is padded to take as long as a real password check. It counts
password attempts on held accounts, and is expected while people try their
old passwords after a restore.

A request whose task fails logs `Sign-in unlock request failed: <error
module>` or `Sign-in unlock request exited`, at `warning`, and never the
address. A mailed link, a redeemed one and a refused one are recorded in the
site's [security log](security-events.md#what-is-recorded), not as telemetry.

## MCP calls to tools a key was not given

`/mcp` offers `update_tag`, `update_category`, `create_content_link` and
`update_content_link` only to an API key minted with
[Live writes](mcp.md#live-writes). A `tools/call` naming one of them from any
other key is answered `Tool not found` before any action runs, and emits
`[:kiln_cms, :mcp, :live_write_refused]` (`KilnCMSWeb.Mcp.LiveWrites`):

| Measurement | Metadata |
|---|---|
| `count`, always `1` | `tool_name`, `key_id`, `key_access` (`:read`, `:read_write` or `:draft_write`), `tenant` |

The tool's arguments are never included. The event is not in
`KilnCMSWeb.Telemetry.metrics/0`; attach a `:telemetry` handler to count it.
A key that keeps asking for tools it was not given is worth a look: its
client may be a model steered by text it read in your content. Nothing was
written, so the call is not in the security log.

## Delivery client classes

Every request on the `:delivery` rate limit (public pages, `/search`, media
downloads and streams) emits `[:kiln_cms, :delivery, :client_class]` from
`KilnCMSWeb.Plugs.RateLimit`, with measurement `count` (always `1`) and two
metadata fields ([bot-budgets.md](bot-budgets.md), #2243):

- `:class` -- the class the request was **charged** as: `:browser`,
  `:search_engine`, `:ai_crawler`, `:declared_bot` or `:empty`. This is what the
  `User-Agent` claims, except that since #2254 a search-engine claim that DNS
  has proven false is charged, and reported, as `:empty` (see
  [Crawler verification](#crawler-verification)).
- `:result` -- `:allowed`, or `:throttled` when that class's ceiling refused it.

The user agent, the address and the org are deliberately not in the event. It is
exported as the counter `kiln_cms.delivery.client_class.count` (Prometheus:
`kiln_cms_delivery_client_class_count`), tagged `class` and `result`: at most ten
series.

Useful Grafana panel: `sum(rate(kiln_cms_delivery_client_class_count[5m])) by (class, result)`.
It shows the traffic mix, and which classes are being refused. A steady
`declared_bot` or `empty` throttle rate is the feature working. A `search_engine`
throttle rate after a site lowered that class can slow indexing. A sudden
`browser` throttle rate is ordinary flood limiting, as before. Apart from
search-engine claims proven false, the class is only a claim, so read the split
as "what clients say they are". An `empty` series that grows after upgrading to
#2254 may be spoofed search-engine claims; the
`kiln_cms_delivery_unverified_crawler_count{reason=~"failed|not_listed"}`
series below separates them.

## Crawler verification

A `:delivery` request whose user agent names a search engine is checked against
the engine's published IP ranges (#2586) and DNS (#2254,
`KilnCMS.CrawlerVerification`; see
[bot-budgets.md](bot-budgets.md#verified-search-engines)). Five events cover
it. None carries an address, a hostname, a user agent or an org.

| Event | Emitted | Measurements | Metadata |
|---|---|---|---|
| `[:kiln_cms, :delivery, :unverified_crawler]` | by `KilnCMSWeb.Plugs.RateLimit`, once per search-engine request whose claim is not verified | `count` (always `1`) | `engine`, `reason` |
| `[:kiln_cms, :crawler_verification, :lookup]` | once per finished background lookup | `duration` (native units) | `engine`, `result`, `reason` |
| `[:kiln_cms, :crawler_verification, :skipped]` | once per lookup that was not started | `count` (always `1`) | `engine`, `reason` |
| `[:kiln_cms, :crawler_verification, :ranges_fetch]` | by `KilnCMS.CrawlerVerification.RangesWorker`, once per vendor per fetch of the published IP lists | `count` (always `1`) | `engine`, `result` |
| `[:kiln_cms, :crawler_verification, :sighting_unavailable]` | by `KilnCMS.CrawlerVerification.listing_overdue?/3`, once per first-sighting question the database could not answer (#2852); with the smart 404 guard on only | `count` (always `1`) | `engine`, `reason` |

- `engine` -- `:google`, `:bing`, `:duckduckgo`, `:baidu`, `:yandex`,
  `:apple`, `:seznam` or `:mojeek`: what the user agent claims.
- `reason` on `unverified_crawler` -- `:failed` (proven false by DNS:
  charged as `empty`), `:not_listed` (DuckDuckBot from an address outside
  DuckDuckGo's fresh published list, #2852: charged as `empty` too; before
  #2852 this was `:failed`), `:pending` (a lookup is running or was just started), `:error` (the
  last lookup got no DNS answer), `:forward_error` (the PTR named a host under
  the engine's domain and that host's A/AAAA query got no answer, though it
  had a full per-query budget, #2588; a forward query cut short by a slow PTR
  answer is `:error`; the reason covers every such host, whether or not it is
  one of the documented crawl hosts the 404 guard exempts, #3451), `:skipped`
  (no lookup could start),
  `:unverifiable` (DuckDuckBot while its list is missing or stale, or over
  IPv6) or `:not_public` (a private or
  `TRUSTED_PROXIES` address, or a forwarding header nothing trusts). Every
  reason but `:failed` and `:not_listed` keeps the search-engine class, held
  to the browser limit. The `lookup` event of a lookup that leaves a claim at
  `:forward_error` reports `result` `:error` (or `:timeout`). A verified claim, and every claim while `KILN_CRAWLER_VERIFICATION` is
  off, emits nothing here.
- `result` on `lookup` -- `:verified`, `:rejected`, `:timeout` (the 3-second
  deadline, or the resolver's own timeout) or `:error`. Its `reason` is `nil`,
  the rejection (`:no_ptr`, `:wrong_domain`, `:forward_mismatch`) or the error
  (`:timeout`, `:servfail`, `:refused`, `:formerr`, `:notimp`,
  `:econnrefused`, `:nxdomain`, or `:other`).
- `reason` on `skipped` -- `:busy` (16 lookups already running on this node)
  or `:rate_limited` (the address's network, or the node, used its lookup
  budget for the minute).
- `reason` on `sighting_unavailable` -- `:connection` (no database
  connection, or the statement timed out), `:ownership` (no sandbox owner, in
  tests), `:postgres` (Postgres refused the statement: the
  `crawler_sightings` table missing, a missing grant) or `:other`. While it
  rises, DuckDuckBot claims outside the list are not counted by the 404 guard
  except where a node already holds the client's first sighting, and the node
  logs `Crawler sighting store unavailable (…)` at `:error` at most once a
  minute. Each client is asked about again only after 30 seconds
  (`:listing_retry_ms`), which bounds the rate.
- `engine` on `ranges_fetch` -- `:google`, `:bing`, `:apple` or
  `:duckduckgo`, the engines that publish a list.
- `result` on `ranges_fetch` -- `:ok` (fetched and installed); `:http_error`
  (an answer other than 200, a redirect included), `:transport_error` (no
  connection or no answer), `:too_large` (over 512 KB) or `:blocked` (the
  host resolved to an address `KilnCMS.SafeFetch` refuses); `:invalid` (not
  the expected JSON), `:no_prefixes`, `:too_many`, `:too_broad` or
  `:not_public` (the list was refused, see
  [Published IP ranges](bot-budgets.md#published-ip-ranges)); or `:other`.
  Anything but `:ok` keeps the list held before, which stops counting once it
  is 24 hours old.

Exported metrics (Prometheus names in brackets):

- `kiln_cms.delivery.unverified_crawler.count`, tagged `engine` and `reason`
  (`kiln_cms_delivery_unverified_crawler_count`).
- `kiln_cms.crawler_verification.lookup.count`, tagged `engine` and `result`
  (`kiln_cms_crawler_verification_lookup_count`).
- `kiln_cms.crawler_verification.lookup.duration`, a distribution in
  milliseconds tagged `result`
  (`kiln_cms_crawler_verification_lookup_duration_bucket` / `_sum` / `_count`).
- `kiln_cms.crawler_verification.skipped.count`, tagged `reason`
  (`kiln_cms_crawler_verification_skipped_count`).
- `kiln_cms.crawler_verification.ranges_fetch.count`, tagged `engine` and
  `result` (`kiln_cms_crawler_verification_ranges_fetch_count`).
- `kiln_cms.crawler_verification.sighting_unavailable.count`, tagged
  `reason` (`kiln_cms_crawler_verification_sighting_unavailable_count`).

Useful panels:

- `sum(rate(kiln_cms_crawler_verification_lookup_count[5m])) by (result)`:
  a real crawler's lookups end `verified`, a spoofer's `rejected`. A steady
  `timeout` or `error` share means the node cannot reach its resolver.
- `sum(rate(kiln_cms_delivery_unverified_crawler_count[5m])) by (reason)`:
  `failed` is claims DNS proved false and `not_listed` DuckDuckBot claims
  outside DuckDuckGo's list, both charged as `empty`; a large `not_public`
  share means the node sees a proxy's address (list every hop in
  `TRUSTED_PROXIES`).
- `sum(rate(kiln_cms_crawler_verification_skipped_count[5m])) by (reason)`:
  should be near zero. A steady `busy` rate means lookups are slow.
- `sum(increase(kiln_cms_crawler_verification_ranges_fetch_count{result!="ok"}[1d])) by (engine, result)`:
  should be zero. With the defaults each engine is fetched about four times a
  day; four failures in a row and that list is stale. For a per-node answer,
  `KilnCMS.CrawlerVerification.Ranges.status/0` over `rpc` reports each list's
  count, age and freshness (see
  [Check that a node can verify crawlers](bot-budgets.md#check-that-a-node-can-verify-crawlers)).
- `sum(increase(kiln_cms_crawler_verification_sighting_unavailable_count[15m])) by (reason)`:
  should be zero. Anything else means the 404 guard cannot read or record
  when it first saw a DuckDuckBot address outside the list; `postgres` right
  after an upgrade usually means the migration has not run.

Four warnings are also logged, each once per node: the first time the
concurrency limit turns a lookup away, after 20 lookups in a row got no DNS
answer (that one names `KILN_CRAWLER_VERIFICATION=false`; an answered PTR query
ends the run even when the forward query after it fails or runs out of time,
#2840, #4013, so a node on which only forward queries fail shows it only in
`lookup`'s `result` and `reason`), "Crawler verification could not charge a
lookup to the rate limiter ..." the first time the limiter fails while a lookup
is being charged (#4013; the claim goes unchecked), and "Crawler
verification could not refund a rate-limit charge ..." if a lookup turned away
as busy could not give back its lookup-budget charge (#2588; it then keeps the
charge, and requests are unaffected). The published IP lists (#2586) add three:
"Crawler verification: <engine>'s published crawler IP ranges are missing or
stale ...", once per engine per node from the 10-minute check until that list
is fresh again; "Crawler verification: could not refresh the published
crawler IP ranges of <engines> ...", once per fetch job that had a failure;
and "Crawler verification: could not queue a range fetch: ...", when a node
could not insert its boot or stale-list fetch job (the next check or the
schedule tries again). With the smart 404 guard on, "Crawler sighting store
unavailable (<the database error>); list-only search-engine claims (#2852)
are not counted as overdue on this node, ..." is logged at `:error`, at most
once a minute per node, while the database cannot answer a first-sighting
question; it names no address.

The resolver-health canary (#2588) emits no event and is not counted in
`lookup`: with the smart 404 guard on, a node on which no lookup's PTR query
has been answered for a minute sends one PTR query a minute for `8.8.8.8` to tell a failing
resolver from a silent reverse zone, or from a silent name that is not one of
the engine's documented crawl hosts (#3451; see
[Block scanners automatically](ip-blocking.md#block-scanners-automatically)).

## Breached-password checks

Every lookup the breached-password check makes (#2240) emits one event,
`[:kiln_cms, :password, :breach_check]`, from
`KilnCMS.Accounts.Changes.CheckBreachedPassword` (for an administrator's
sign-in, called by `KilnCMS.Accounts.Preparations.CheckBreachedPasswordAtSignIn`,
#2407). Nothing is emitted when the policy resolves to off (including
`BREACHED_PASSWORD_CHECK=false`) or when a sign-in is not checked, and nothing
identifying the password, its hash, the account or the org is ever in the event.

| Event | Fired by | Metadata |
|-------|----------|----------|
| `[:kiln_cms, :password, :breach_check]` | a register, change-password, reset, first-run-setup or accept-invitation action, or an administrator's password sign-in on a site that checks at sign-in; once per lookup | `result`, `action`, `policy`, `enforcement`, `reason` |

- **Measurements:** `:duration` (native units) and `:count` (always `1`).
- `:result` -- `:clean`, `:breached`, or `:error` (could not tell).
- `:action` -- `:register`, `:change`, `:reset`, `:bootstrap`, `:invite`
  (accepting an invitation with a password) or `:sign_in` (an administrator
  signing in, #2407).
- `:policy` -- the policy applied to this account: `:warn` or `:block`.
- `:enforcement` -- `:blocked`, `:warned`, or `:allowed` (clean, or an error: the check fails open). With `action: :sign_in`, `:blocked` means the sign-in was refused and the person sent to reset their password.
- `:reason` -- on `:error` only: `:timeout`, `:http_status`, `:transport`,
  `:blocked` or `:malformed`; otherwise `nil`.

A rising share of `result: :error` means the node cannot reach
`api.pwnedpasswords.com` (egress firewall, outage) and passwords are being
accepted unchecked (and, for `action: :sign_in`, administrators signed in
unchecked). A sign-in lookup gives up sooner than one made while a password is
set: `config :kiln_cms, KilnCMS.Accounts.BreachedPassword, sign_in_deadline:
1_500` (milliseconds) against `deadline: 3_000`, so a slow provider shows up as
`reason: :timeout` on `sign_in` first. The counter `kiln_cms.password.breach_check.count`
(tags `result`, `action`, `enforcement`) is defined in
[`KilnCMSWeb.Telemetry.metrics/0`](../lib/kiln_cms_web/telemetry.ex); alert on
the `result="error"` share.

## Malware scans

Every `KilnCMS.AntiVirus.scan/1` (#2263) emits one event,
`[:kiln_cms, :antivirus, :scan]`. The files visitors send with a public form
are what is scanned ([Take a file on a form](forms.md#take-a-file-on-a-form)):
a PDF or an image twice, as it arrived and as it is stored, and an Office
file once. The event never carries a file name or a signature's name.

- **Measurement:** `:duration` (native units), waiting for a free slot included.
- `:result` -- `:clean`, `:infected`, or `:error` (the file could not be
  vouched for, and is refused).
- `:reason` -- on `:error`: `:not_configured`, `:invalid_config`, `:busy`,
  `:unreachable`, `:timeout`, `:connection_lost`, `:size_limit`,
  `:limits_exceeded`, `:too_small`, `:scanner_error`, `:unexpected_reply`,
  `:unreadable_file` or `:failed`, explained in `KilnCMS.AntiVirus`;
  otherwise `:none`.

The metrics `kiln_cms.antivirus.scan.count` (tags `result`, `reason`) and
`kiln_cms.antivirus.scan.duration` (tag `result`) are defined in
[`KilnCMSWeb.Telemetry.metrics/0`](../lib/kiln_cms_web/telemetry.ex). Every
infected file and every failed scan also logs a warning starting "Antivirus:",
an infected one with the signature's name.

## Form file uploads

Each file a visitor sends with a form (#2263) emits one event when it has
been checked, `[:kiln_cms, :forms, :upload]`, from
`KilnCMS.Forms.Uploads`. It says how the file ended and nothing else: no
file name, size, form or site.

- **Measurement:** `count`, always `1`.
- `:result` -- one of:

| `result` | The file |
| --- | --- |
| `:accepted` | passed every check and the scan, and goes on to be stored |
| `:infected` | was refused by the scanner |
| `:not_scanned` | could not be scanned: the scanner didn't answer, was busy or isn't set up. Compare with `reason` on the scan event above |
| `:unreadable` | could not have its metadata removed (a damaged file, mostly) |
| `:strip_unavailable` | is a PDF, and the server has no usable `qpdf` |
| `:macros` | is an Office file with macros |
| `:encrypted`, `:restricted` | is protected by a password, or a PDF that limits its use |
| `:unsupported_type`, `:empty`, `:too_large` | is no accepted type, has no bytes or is over the size limit. Rare here: these are normally refused earlier, before the event |
| `:not_stored` | passed, and the store then refused it. Emitted after the file's `:accepted` |

A file refused before anything reads it emits nothing: one that is too
large, empty or of no accepted type by its first bytes, one on a submission
whose other fields or human check failed, and one over a byte budget
([File limits](forms.md#file-limits)). So the event counts scanner and
storage work, not attempts.

It is exported as the counter `kiln_cms.forms.upload.count`, tagged by
`result`. Worth an alert: a rising share of `:not_scanned` (the
scanner is down, so every file is refused) and any `:not_stored`, which
also logs a warning that names the form's id and never the file.

## Human verification

The adaptive sign-in and registration check and the check on public forms
([human-verification.md](human-verification.md), #2249) emit three events.
No address, account, token, secret or anything the provider echoed is ever in
any of them.

| Event | Fired by | Measurements | Metadata |
|-------|----------|--------------|----------|
| `[:kiln_cms, :challenge, :decision]` | `KilnCMS.Challenge.Gate`, once per password sign-in or registration that the check applies to, and once per submission to a form that asks for a check | `count` (always `1`) | `action`, `decision` |
| `[:kiln_cms, :challenge, :verify, :stop]` | `KilnCMS.Challenge.verify/4`, once per token check (only when a check is required) | `duration` (native units) | `provider`, `action`, `result`, `source` |
| `[:kiln_cms, :challenge, :probe, :stop]` | `KilnCMS.Challenge.probe_outage/1`, once per outage probe actually sent: a required sign-in or registration with no token, at most once per node per `outage_probe_interval` (#2499). Never for a form, and never counted as a token check | `duration` (native units) | `provider`, `result`, `armed` |

- `:action` -- `:sign_in`, `:register` or `:form`.
- `:decision` -- `:not_required` (under both thresholds), `:passed`,
  `:missing` (a check was required and no token came), `:failed` (the provider
  refused the token), `:fail_open` (the provider could not be asked and the
  attempt was let through), `:fail_closed` (could not be asked, and this
  sign-in was refused because its address is past `ip_closed_after`) or
  `:overloaded` (this node could not run the check, and the attempt was
  refused). A check this node could not run while its outage window was
  already open is decided like an attempt with no token during an outage, so
  it is `:fail_open` or `:fail_closed`, not `:overloaded`. So is one for a
  sign-in asked for the check only by crowd pressure (its network, or the
  installation), with its address's and client address's own counts under
  their thresholds.
  Registration is never `:fail_closed`. A `POST /api/auth/sign_in` with
  `CHALLENGE_API_SIGN_IN` off, or anything with the feature off, emits nothing.
- For `action: :form` the decision is what happened to the submission:
  `:passed`; `:failed` (refused, the visitor got the form back); or one of
  the three *held* outcomes, stored in Spam and not acted on: `:missing` (no
  token), `:wrong_host` (solved on a host the form doesn't accept) or
  `:unavailable` (the provider could not be asked, this node could not run the
  check, or the site's own settings can't be used). When a site's settings
  can't be read, or its provider is no longer available, no token is checked:
  there is a decision and no verify event. A form never fails open or closed,
  and is never `:overloaded`:
  only `:result` tells the two kinds of `:unavailable` apart. A form that does
  not ask, a submission with a field error and a tripped honeypot emit nothing.
- `:provider` -- the id the operator chose, or for a form with the
  [site's own keys](human-verification.md#a-sites-own-keys) the one the site
  chose: `"turnstile"`, `"recaptcha"`, or a plugin provider's id.
- `:source` -- whose keys the token was checked with: `:operator`, or `:site`
  for a form with the site's own. Always `:operator` for sign-in and
  registration. It is on the event only: none of the metrics below is tagged
  with it, so to split them, attach a handler of your own.
- `:result` -- `:passed`; a refusal: `:missing` and `:malformed` (Kiln's own
  check before the provider is asked), `:invalid`, `:expired`,
  `:hostname_mismatch`, `:action_mismatch`; or why the provider could not be
  asked: `:timeout`, `:transport`, `:http_status`, `:malformed_response`,
  `:not_configured` (the secret is unreadable, or the provider rejected a
  site's own, or named the operator's as wrong in a `200` answer),
  `:crashed`; or why this node could not run the check: `:busy`,
  `:too_many_outbound_requests`, `:lookup_unavailable` or `:no_socket` (see
  [When this server cannot run the check](human-verification.md#when-this-server-cannot-run-the-check)).
  Those four never start or extend the outage window, and when more than one
  applies, a wait for a slot comes first, then `:busy`, then a lookup, then
  `:no_socket`. A provider answering outside its contract is counted
  conservatively: a refusal Kiln does not know is `:invalid`, and any other
  unexpected answer is `:crashed`. A wrong secret of the operator's shows as
  `:invalid` as both providers answer today: Cloudflare names it in a `400`,
  and the log says so; Google answers with the code for a bad token.
- For the probe, `:result` is `:healthy` (the provider gave a real answer,
  normally refusing the probe's fixed token) or the class it could not be
  asked under: `:timeout`, `:transport`, `:http_status`,
  `:malformed_response` and `:not_configured` start the outage window
  (`armed: true`). `:crashed` (the probe's own task failed) does not, and nor
  do `:busy`, `:too_many_outbound_requests`, `:lookup_unavailable` and
  `:no_socket` (this node could not run the probe): `armed: false`. The
  attempt is then refused as `decision: :missing`. The probe still counts as
  that node's one for `outage_probe_interval`.

Metrics, in [`KilnCMSWeb.Telemetry.metrics/0`](../lib/kiln_cms_web/telemetry.ex):

- `kiln_cms.challenge.decision.count`, tagged `action` and `decision`;
- `kiln_cms.challenge.verify.stop.count`, tagged `provider`, `action` and
  `result`;
- `kiln_cms.challenge.verify.stop.duration`, a distribution in milliseconds,
  tagged `provider`.
- `kiln_cms.challenge.probe.stop.count`, tagged `provider` and `result`;
- `kiln_cms.challenge.probe.stop.duration`, a distribution in milliseconds,
  tagged `provider`.

Useful Grafana panel:
`sum(rate(kiln_cms_challenge_decision_count[5m])) by (action, decision)`.

Alert on a sustained `decision="fail_open"` share: tokens are not being
checked, and sign-ins that needed a check are getting through without one.
Alert on `decision="overloaded"` too: this node can't run checks and is
refusing the sign-ins and registrations that need one. For the reason, and for
the checks that `decision` doesn't show as `overloaded` (a form's, or one in an
open outage window), use the verify counter:
`sum(rate(kiln_cms_challenge_verify_stop_count{result=~"busy|too_many_outbound_requests|lookup_unavailable|no_socket"}[5m])) by (action, result)`.
Don't count those four results as provider failures. The log says "Human
verification could not run on this node (...)", with the reason, at most once a
minute per node. For `lookup_unavailable`,
[check the node's lookup](human-verification.md#check-that-each-node-can-look-up-its-provider).
It can't tell a problem with this node's DNS from one with the provider's.
These results don't cover every fault on the node: some still show as a
provider failure (see
[What still counts as the provider being down](human-verification.md#what-still-counts-as-the-provider-being-down)).
On forms, watch `action="form"`: a rise in `unavailable` is the provider
path, or this node, which `result` tells apart (submissions are being held,
not admitted), and a steady
`wrong_host` is almost always a headless site whose host is not in
`CHALLENGE_HOSTNAMES`. The log then says "A form submission's
human-verification token was solved on "www.example.org", which this
deployment does not serve; it was held as spam. If that is your own site,
add it to CHALLENGE_HOSTNAMES." at most once a minute per node, naming the
host the provider reported. A high `missing` share on a form usually means a
headless front end is not sending `_kiln_challenge`.
`result="not_configured"` in the verify counter is a secret that can't be read, or
that the provider named as wrong in a `200` answer, and with `action="form"` it may be one site's own, unreadable or
wrong, rather than yours: the log line then starts "Human verification for site" and names it.
`timeout` or `transport` is usually the network path to the provider
(`challenges.cloudflare.com` for Turnstile, `www.recaptcha.net` for
reCAPTCHA). `result="invalid"` on nearly every check, with
no `passed`, points at a wrong secret first. Any `fail_closed` means password sign-in is being
refused for some addresses, and the log says "Human verification is
unavailable (...); refusing password sign-ins from client addresses past the
failure threshold until the provider answers." at most once a minute per node.

The probe counter is quiet on a healthy deployment: at most one `healthy`
per node every 30 seconds, and only while tokenless sign-ins or
registrations that need a check keep arriving with no real answer from the
provider in between. `timeout`, `transport`, `http_status`,
`malformed_response` and `not_configured` mean a node found the provider
unavailable and started waiving checks within their bounds, so read them next
to `decision="fail_open"`. `timeout` or `transport` while the provider is up
for everyone else usually points at this server's connection to it (egress,
for example). `crashed`, `busy`, `too_many_outbound_requests`,
`lookup_unavailable` and `no_socket` waive nothing. The last four are this node
failing to run the probe, so look at them as you would for a check.

Configuration problems are reported at boot through `KilnCMS.Config.Report`
(a log warning and a Sentry message, grouped by source), so a misnamed
provider is visible before anyone signs in:

| Sentry source | When |
|---|---|
| `CHALLENGE_PROVIDER` | `CHALLENGE_PROVIDER` is not a provider id ("CHALLENGE_PROVIDER is set to an unrecognized value ..."), names an id no installed provider answers to ("... but names no installed provider (installed: turnstile, recaptcha) ..."), or names a plugin provider that fails the provider contract ("... does not meet the provider contract: ..."). Human verification is off in all three. |
| `CHALLENGE_API_SIGN_IN` | A usable provider with sign-in checks on, and `CHALLENGE_API_SIGN_IN` unset ("CHALLENGE_API_SIGN_IN is not set, so POST /api/auth/sign_in is not asked for a human-verification check. A later release will ask it by default whenever a provider is configured. Set CHALLENGE_API_SIGN_IN=true to ask it now, or CHALLENGE_API_SIGN_IN=false to keep today's behaviour.") or set to a value Kiln cannot read ("CHALLENGE_API_SIGN_IN has a value that could not be read, ..."). Set it to `true` or `false`; see [For API clients](human-verification.md#for-api-clients). |
| `challenge_response_fields` | An installed plugin's provider posts its token under a field the request log does not filter ("A human-verification provider posts its token as ..., which the request log does not filter: add it to config :phoenix, :filter_parameters."). It names the list that is in use: Phoenix's own when an overlay sets it, else `config :kiln_cms` (which only warns when that list is a `{:keep, ...}`). Add it there; see [Privacy](human-verification.md#privacy). |
| `filter_parameters_kiln` | An overlay sets `config :phoenix, :filter_parameters` itself, and that list misses an entry of Kiln's own (`config :kiln_cms, :filter_parameters`), such as `email` ("config :phoenix, :filter_parameters replaces Kiln's own list and does not filter ...") (#2508). Move the list to `config :kiln_cms, :filter_parameters`, or add the entries; see [Privacy](human-verification.md#privacy). |

CA certificates that can't be loaded at boot, or not within 2 seconds, are
logged as a plain warning, not through `KilnCMS.Config.Report`: "Human
verification is configured, but this server's CA certificates ..." (see
[Certificates are loaded at boot](human-verification.md#certificates-are-loaded-at-boot)).

A missing site key or secret is not a boot warning: it is logged ("... has no
site key (CHALLENGE_SITE_KEY) ...") at most once a minute per node, when a
page first asks.

## Failed sign-ins across many accounts

The failed sign-in count across accounts
([human-verification.md](human-verification.md#failed-sign-ins-across-many-accounts))
emits one event. It is not in `KilnCMSWeb.Telemetry.metrics/0`, so it does
not reach Prometheus: attach a `:telemetry` handler to count it. No email
address, client address, network or account is ever in it.

| Event | Measurements | Metadata |
|-------|--------------|----------|
| `[:kiln_cms, :sign_in, :velocity]` | `count` (always `1`) | `event`, and more by `event` (below) |

- `event: :failure` -- a password sign-in failed on its credentials and was
  counted. Also `first_seen` (`true` when it is the window's first failure
  for that email address) and `network` (`:counted`, or `:skipped` when
  there is no client address or it is never a network: loopback, private,
  shared, unique-local, link-local or in `TRUSTED_PROXIES`).
- `event: :release` -- an email address with a failure in the window signed
  in, resolving it for the installation. Once per address per window.
- `event: :network_pressure` -- a sign-in needed the check because of its
  network alone (the per-account and per-address counts had not asked for
  it): on `/sign-in`, or on `POST /api/auth/sign_in` from an IPv6 client
  while `CHALLENGE_API_SIGN_IN` is on. Only where a usable provider applies.
- `event: :instance_pressure` -- a browser sign-in needed the check because
  the installation is under pressure alone (the per-account and per-address
  counts had not asked, and its network is not under pressure). Only where a
  usable provider applies and `KILN_SIGN_IN_INSTANCE_CHALLENGE` is on.
- `event: :known_device` -- a sign-in would have needed the check for crowd
  pressure, and the browser's known-device cookie vouched for the address
  typed, so it was not asked. Also `axis`: `:network` or `:instance`, the
  pressure it lifted.
- `event: :instance_pressure_state` -- this node's reading of
  installation-wide pressure changed. Also `state`: `:on` or `:off`. Each
  node emits its own, on the first read after a change (reads are cached
  for 5 seconds), or at once with `:on` when this node counted the
  crossing.
- `event: :threshold` -- the installation crossed a threshold and this node
  recorded the window's `sign_in_velocity_exceeded` event. Also `reason`:
  `:distinct` (unresolved addresses) or `:failures` (failures in all). At
  most once per window across the cluster.

A steady rate of `:network_pressure` means people on some network are asked
for the check on `/sign-in`; compare it with
`kiln_cms.challenge.decision.count` for `action="sign_in"`. An
`:instance_pressure_state` `:on` with no `:off` for a long time means the
installation has stayed past its thresholds; `:instance_pressure` then
counts the sign-ins asked for the check because of it, and `:known_device`
those spared it. A high share of
`network: :skipped` among `:failure` events usually means Kiln sees a
proxy's private address instead of the visitors' own: check
`TRUSTED_PROXIES`.

When the event or its alert cannot be written, the application log says
"Security alerts: the failed sign-in signal was not recorded (...)", with
the error's module in the brackets.

## Security posture checks

Each check on the [Security posture](security-posture.md) page (#2252) emits
an event when it finishes, from `KilnCMS.Security.Posture.Runner`. The events
carry the check's id and outcome, never what it found.

| Event | Fired by | Measurements | Metadata |
|-------|----------|--------------|----------|
| `[:kiln_cms, :security_posture, :check, :stop]` | every check, once per report | `duration` (native units) | `id`, `status`, `error` |
| `[:kiln_cms, :security_posture, :check, :exception]` | a check that raised, threw or exited, in addition to `:stop` | `duration` (native units) | `id`, `kind` |

- `:status` -- `:pass`, `:warn`, `:fail`, `:unknown`, `:n_a`, or `:error`
  when the check produced no result.
- `:error` -- with `status: :error`: `:crashed`, `:timeout`,
  `:invalid_result` or `:busy` (no room under the checks' task supervisor);
  otherwise `nil`.
- `:kind` -- `:error`, `:throw` or `:exit`.

No metric is defined for these by default. A crashed check is also logged,
with its stack trace: "Security posture check `<id>` (`<module>`) failed
with ...". A plugin check the core skips is logged at warning level when the
page runs ("Security posture: ... is not a usable check and is skipped", "...
takes the reserved id ...", "... repeats the id ...").

These events say how the checks ran, not what the site's settings are. To
alert on the posture itself (a line turning **Fix now**), poll
`GET /api/security/posture` with a site administrator's read-only API key:
see [Monitor the posture from a script](security-posture.md#monitor-the-posture-from-a-script)
and the [API guide](api.md#security-posture-monitoring). A run for that
endpoint emits the same events, at most once per site and scope set every
30 seconds on each node. To alert on a particular plugin (a new security
notice, a changed package on Hex), poll `GET /api/security/plugin-health`
with a platform administrator's read-only key
([API guide](api.md#plugin-health-monitoring)); it runs no check and emits
none of these events. To fill a node's cold cache first, call
`POST /api/security/plugin-health/check` with a platform administrator's
bearer JWT or read-write key
([Start a plugin health check](api.md#start-a-plugin-health-check)); each
call writes one `info` line to the server log.

A plugin whose security checks can't be read within a second (#3846) is
logged once per node at warning level, "Security posture: the checks of
`<plugin>` could not be read (it took longer than 1000 ms); they are one
"could not run" line in each report. Logged once per node.", and one whose
whole manifest can't be read, "Plugins: the manifest of `<plugin>` could
not be read (...); System and mix kiln.plugins.list show it as unread.
Logged once per node." Neither emits an event.

## Crypto and secret strength at boot

Each boot logs what this node's cryptography offers against a quantum
computer (#3818), read from `:crypto`, `:ssl` and `:ssh`, with no network
call. On a node that offers the hybrid key exchange it is one `info` line,
such as (the OpenSSL version is whatever this node's OTP was built
against):

```text
Crypto: OpenSSL 4.1.1 1 Dec 2026; ML-KEM yes, ML-DSA yes; hybrid TLS group x25519mlkem768 offered; hybrid SSH key exchange mlkem768x25519-sha256 offered
```

A production node without ML-KEM, the hybrid TLS group or the hybrid SSH
key exchange reports a warning through `KilnCMS.Config.Report` instead
(a log warning and a Sentry message), with Sentry source `crypto`: "This
release offers no post-quantum key exchange (…). Connections it opens to
Postgres, storage, webhooks, mail and SFTP use classical key exchange only.
…". Boot goes on either way. The fix is the image build; see
[Post-quantum key exchange](security-posture.md#post-quantum-key-exchange).

A production boot also reports a weak `SECRET_KEY_BASE` (#3827), with
Sentry source `SECRET_KEY_BASE`. The message starts `SECRET_KEY_BASE`, says
which problem it found (a value published in Kiln's own repository, under
64 bytes, under about 256 bits of entropy, or repeating itself), and never
includes the value. See
[When the boot log says the value is weak](secrets-rotation.md#when-the-boot-log-says-the-value-is-weak).

## Security log and alerts

Writing to the [security log](security-events.md) and claiming a
[security alert](security-alerts.md) never fail the sign-in or action they
report on, so a lost write is visible only in the application log and on
these events. None is in `KilnCMSWeb.Telemetry.metrics/0`, so none reaches
Prometheus: attach a `:telemetry` handler to count them, or alert on the log
lines.

| Event | Emitted when | Measurements | Metadata |
|-------|--------------|--------------|----------|
| `[:kiln_cms, :security, :event_failed]` | A security event could not be written. Also logged at `error`: `security event <type> not recorded: ...` | `count` (always `1`) | `type` |
| `[:kiln_cms, :security, :event_sampled_out]` | An event was dropped on purpose: a failed sign-in, an admin allowlist refusal or a refused unlock link over its per-address cap, or a repeat lockout in the same window | `count` (always `1`) | `type` |
| `[:kiln_cms, :security, :alert_failed]` | An alert could not be claimed and will not be sent, or a claimed alert used its 10 delivery attempts and was stamped failed (`reason: :delivery_exhausted`, once per alert). Also logged at `error`: `Security alert <kind> for <scope> could not be claimed and will not be sent: ...`, or `Security alert <id> (<kind>, <phase>) was not delivered after its last attempt; ...` | `count` (always `1`) | `scope`, `kind`, `reason`; `phase` (`:alert` or `:summary`) when `reason` is `:delivery_exhausted` |
| `[:kiln_cms, :api_key, :reuse_detected]` | A rotated-away API key was presented again and its lineage revoked (#2245). Also logged at `warning` | `count` (always `1`) | `key_id`, `lineage_id`, `user_id`, `revoked_ids` |

Wire an alert to `event_failed` and `alert_failed`: either means something
that happened is missing from the record or reached nobody. A sustained rate
of `event_sampled_out` with `type: :sign_in_failed` is a password-guessing
attack. `reuse_detected` carries ids: keep it out of an external sink that
must not hold them.

`kiln_cms.security.api_key_trip.count` (#2245) is in
`KilnCMSWeb.Telemetry.metrics/0`. It counts rate-limit refusals of requests
that carried a credential, on the limits an API key reaches (`api`, `gql`,
`media_upload`, `media_transform`, `plugin_endpoint`, and since #2809
`media_render`, `preview_api`, `unlock`, `feed_join`), tagged `bucket` and
`result`:

- `unverified`: the credential was not a key this server still remembers
  verifying (it forgets a key 2.5 to 5 minutes after the key's last
  successful request there): forged, unknown, revoked, expired, not used here
  recently, or a JWT.
  Nothing is recorded.
- `debounced`: a verified key already noted for this limit in this
  15-minute window, on this server.
- `noted`: a verified key, recorded for the platform's `api_key_rate_limited`
  [alert](security-alerts.md#api-keys-over-a-rate-limit).

The underlying event is `[:kiln_cms, :security, :api_key_trip]` (measurement
`count`). No key, user or address is a tag. A sustained `unverified` rate is
something presenting keys this server has not seen authenticate; `noted`
tells you which limits real clients run into.

Useful Grafana panel: `sum(rate(kiln_cms_security_api_key_trip_count[5m])) by (result, bucket)`.

`[:kiln_cms, :security, :api_key_network_refused]` (#2494, measurement
`count`) fires when a key bound to its own networks is used from outside
them, with `surface` (`api`, `rotate` or `bridge`) and `result`: `noted`, or
`debounced` for a key already noted in this window on this server. It carries
no key, user or address, and is not in `KilnCMSWeb.Telemetry.metrics/0`:
attach a handler to count it. The key's name is in the site's security log,
under `api_key_network_refused`. If every bound key is refused, the server is
probably seeing its proxy's address
([Client addresses](deploy-platforms.md#client-addresses-and-rate-limiting)).

### Refused API credentials

Two events count user tokens the API refused. Neither writes a security event
(a client retrying in a loop must not become a write per request), and neither
carries a token, user or address.

- `[:kiln_cms, :api, :invalid_bearer]` is in `KilnCMSWeb.Telemetry.metrics/0`
  (#2635). With the [Prometheus exporter](#prometheus-and-grafana) on, it is
  `kiln_cms_api_invalid_bearer_count`, labeled `enforced`, `surface`, `read`
  (the event's `read?`: a `?` is not valid in a Prometheus label name) and
  `reason`. This is the count that gates removing
  `KILN_API_REJECT_INVALID_BEARER`
  ([ADR 0017](decisions/0017-an-unverifiable-bearer-flips-on-a-minor-with-a-breaking-note-and-is-counted-first.md));
  the query is under [Useful panels](#useful-panels). `surface="bridge"` is the
  visual-editing bridge socket's `api_key` param when it is not a `kiln_` key
  (#2870). The bridge never accepts a JWT, so a valid user JWT sent there is
  counted too.
- A `kiln_` API key that does not authenticate is counted nowhere, on HTTP
  (its `401`) or on `/ws/bridge` (its refused connect): it is refused whatever
  the flag says, so it is not part of the removal gate. A front end whose
  bridge holds such a key shows it in the browser console instead, as the
  warning `KilnBridge: the live preview connection kept being refused or
  failing; giving up.` ([visual-editing-bridge.md](visual-editing-bridge.md#preview-tokens-and-long-edit-sessions)).
- `[:kiln_cms, :api, :second_factor_required]` is not in the metrics list:
  attach a `:telemetry` handler to count it.

| Event | Emitted when | Measurements | Metadata |
|-------|--------------|--------------|----------|
| `[:kiln_cms, :api, :invalid_bearer]` | A `Bearer` token that does not verify reached `/api/*` or `/gql`, or a `token` or bearer `authorization` connect param that does not verify reached `/ws/gql`, or an `api_key` connect param that is not a `kiln_` key reached `/ws/bridge` (#2161, #2634, #2632, #2870). Emitted whether or not it is refused (`KILN_API_REJECT_INVALID_BEARER`) | `count` (always `1`) | `enforced` (refused or not), `surface` (`:json_api`, `:graphql`, `:media`, `:bridge`, `:other`; `/ws/gql` is `:graphql`), `read?` (always `true` for `/ws/gql` and `/ws/bridge`), `reason` (`:expired`, `:malformed`, `:invalid`) |
| `[:kiln_cms, :api, :second_factor_required]` | A verified user JWT on `/api/*`, `/gql` or `/api/feed` was refused `403` because the site requires a second factor of its account and the deadline has passed (#2247). Not emitted for `/ws/gql` or `/ws/collab` refusals | `count` (always `1`) | `surface` (`:json_api`, `:graphql`, `:feed`, `:other`) |

A steady `second_factor_required` rate after a site turns on a requirement is
a script or app signing in as a person who has not set up a second factor:
move it to an API key. The sign-ins themselves are in the security log as
`second_factor_required` ([Security log](security-events.md#what-is-recorded)).

## Backups

In-app backups, the last-good and hold markers, retention and the in-app
backup schedules emit `[:kiln_cms, :backups, …]` events. Five of them are in
`KilnCMSWeb.Telemetry.metrics/0` (#2487, #2931), each labeled by a small
enumeration and nothing else:

| Metric | Type | Label | Counts |
|--------|------|-------|--------|
| `kiln_cms_backups_retention_skipped_count` | counter | `scope` (`local`, `destination`) | Retention passes that deleted nothing because they couldn't start. Backups build up while it rises. |
| `kiln_cms_backups_retention_stopped_count` | counter | `scope` | Retention passes that stopped part-way through deleting. |
| `kiln_cms_backups_retention_store_kept_count` | sum of `count` | `scope` (`destination`) | Old backups retention chose that an S3 destination would not delete: a version under Object Lock, or a key that may not delete. They stay in the bucket and are tried again after the next backup. Not a failed pass, and expected on a [ransomware-resistant setup](backups.md#a-ransomware-resistant-setup). |
| `kiln_cms_backups_hold_deleted_outside_count` | sum of `count` | `scope` (`local`) | Backups a schedule or an editor operation keeps found deleted outside the app, usually by a host `scripts/backup.sh` older than the hold markers. |
| `kiln_cms_backups_notice_failed_count` | counter | `kind` (`retention`, `held_deleted`) | Warnings that couldn't be recorded, so the Backups page and Home don't show them. The log line and the events above still fire. |

The events also carry the reason and, on a destination, its key; neither is
a label. Useful alert: `increase(kiln_cms_backups_retention_skipped_count[1d]) > 0`.

The rest are not metrics: attach a `:telemetry` handler to count them.
Each is documented beside the behavior it
reports in [backups.md](backups.md): the run's chain, folded requests,
reclaimed and stranded steps, and the backup directory queues'
`[:kiln_cms, :backups, :dir_queue, …]` under
[How an in-app backup runs](backups.md#how-an-in-app-backup-runs-2218) (worth
alerting on: `:start_failed`, which means a node's backup directory queue
never started, and `[:kiln_cms, :backups, :lock, :stranded]` with
`outcome: :interrupted`, a backup failed because no node had its
directory; also `[:kiln_cms, :backups, :offsite, :partial]`, a backup that
reached only some of its off-site destinations, and
`[:kiln_cms, :backups, :offsite, :failed]`, one that reached none because the
destinations couldn't be read), the re-send events
`[:kiln_cms, :backups, :resend, …]` (#2949) in the same table and under
[Re-send a partly off-site backup](backups.md#re-send-a-partly-off-site-backup),
each S3 request's `[:kiln_cms, :backups, :s3, :request]` (with its duration)
under [How an upload to S3 works](backups.md#how-an-upload-to-s3-works),
`[:kiln_cms, :backups, :upload, :swept]` under
[Resumable uploads](backups.md#resumable-uploads), the
marker events under [The last-good marker](backups.md#the-last-good-marker)
and [The hold markers](backups.md#the-hold-markers) (a held backup deleted
outside the app under
[its own section](backups.md#when-a-backup-a-schedule-keeps-is-deleted-outside-the-app)),
retention's, `[:kiln_cms, :backups, :notice, :failed]` and
`[:kiln_cms, :backups, :status, :notices_unreadable]` under
[When retention is skipped or stops](backups.md#when-retention-is-skipped-or-stops),
and the schedules'
`[:kiln_cms, :backups, :schedule, …]` and
`[:kiln_cms, :backups, :status, :schedules_unreadable]` under
[The scheduler job](backups.md#the-scheduler-job).

## Search budget cuts

A search whose `query_budget` runs out stops its content sections: the ones
still running get `cut_grace` (100 ms by default) to return on their own, and
the rest are killed (#2614; how the budget and the grace work is in
[performance.md](performance.md#search-and-the-pool)). A sweep whose deadline
passes with sections still running emits
`[:kiln_cms, :search, :budget, :cut]` once, from
[`search/budget.ex`](../lib/kiln_cms/search/budget.ex), with measurements
`returned` and `killed` and empty metadata. It fires only when sections run
concurrently (`section_concurrency` above 1, the default), and not for a
search that finished inside its budget.

| Metric | Type | Label | Counts |
|--------|------|-------|--------|
| `kiln_cms_search_budget_cut_returned` | sum of `returned` | none | Sections that returned on their own after the deadline, mostly inside the grace. Each kept its database connection. |
| `kiln_cms_search_budget_cut_killed` | sum of `killed` | none | Sections still running after the grace, killed. |

A killed section that was mid-query costs one database connection: Postgrex
cancels the query in Postgres, and DBConnection drops the connection and
opens a new one. Each such kill logs, at `info` level,
`Postgrex.Protocol (#PID<…>) disconnected: ** (DBConnection.ConnectionError) client #PID<…> exited`.
A killed section that was between queries or waiting for a connection costs
nothing but its unfinished legs, so the reconnects are at most `killed`.
When `killed` keeps rising next to `returned`, the queries in flight at the
deadline run longer than the grace; the per-leg times in `Server-Timing` on a
partial `GET /api/search` response
([api.md](api.md#search-budget-and-server-timing)) show which leg is slow.
The term-evidence gate has its own `gate` entry there, after `fuzzy`; since
#3760 `fuzzy` no longer includes it, so when you compare `fuzzy` with figures
from an earlier release, add `gate` back to the newer one.
Why the budget kills after a grace rather than bounding each query with a
`statement_timeout`, and when to revisit that, is
[ADR 0104](decisions/0104-a-search-the-budget-cuts-gets-a-grace-window-then-a-kill-not-a-server-side-statement-timeout.md).

## Ask answers made plain text

Every generated `/api/ask` answer is normalized to plain text before it is
sent ([rag.md](rag.md#the-answer-is-plain-text)), and each normalization
emits `[:kiln_cms, :ask, :answer_sanitized]` from
[`ask/answer.ex`](../lib/kiln_cms/ask/answer.ex). It fires once per generator
reply that came back as text; a generator that errored, or a disabled or
rate-limited generation, emits nothing. The event carries sizes and flags,
never the question or the answer. It is not in `KilnCMSWeb.Telemetry.metrics/0`,
so attach a handler to read it.

| Event | Measurements | Metadata |
|-------|--------------|----------|
| `[:kiln_cms, :ask, :answer_sanitized]` | `input_bytes` (the generator's reply), `output_bytes` (the answer sent; `0` when it was dropped) | `changed` (the answer differs from the trimmed reply), `rerun` (the first pass failed its final check and the rules ran again), `outcome` (`:ok`, or `:empty` when nothing was left and the response reports `generation: "failed"`) |

A high share of `changed: true` means the model is not following the prompt's
plain-prose rule, which is worth knowing when you choose or tune a model:
those replies lose their formatting and any link no source contains. Any
`rerun: true` with `outcome: :empty` is an answer the rules could not make
plain, dropped rather than sent. If the normalizer itself raises, the answer is
dropped the same way, the event is not emitted, and
`Ask answer normalization failed: <exception module>` is logged at `error`.

## Billing webhooks

The billing webhook sweeper re-enqueues a recorded provider event that has no
job to process it, and gives up on one after 3 re-enqueues, once it is 3 days
old, or when it was recorded before the upgrade that added the sweeper (#3159;
[memberships.md](memberships.md#the-webhook-sweeper)). Each give-up emits one event,
from
[`report_webhook_event_given_up.ex`](../lib/kiln_cms/billing/changes/report_webhook_event_given_up.ex),
after the `gave_up_at` stamp commits. It is not in
`KilnCMSWeb.Telemetry.metrics/0`: attach a `:telemetry` handler to count it.

| Event | Emitted when | Measurements | Metadata |
|-------|--------------|--------------|----------|
| `[:kiln_cms, :billing, :webhook_event, :gave_up]` | The sweeper stopped retrying an acknowledged provider event that was never processed. Once per give-up; a resend from the provider's dashboard clears `gave_up_at`, and a second give-up emits again | `count` (always `1`) | `webhook_event_id` (the `billing_webhook_events` row), `event_id` (the provider's id, `evt_…`, which its dashboard searches by), `type` (the provider's event type), `redrive_count` (re-enqueues made; `nil` for an event recorded before the sweeper, which is given up on without one) |

No payload is attached: it carries customer data. Each give-up also logs at
`error`,
`billing webhook evt_… (customer.subscription.updated) was never processed and will not be retried (re-enqueued 3 times). Fix the cause, then resend the event from the provider's dashboard.`,
and each re-enqueue logs at `warning`,
`billing webhook evt_… (customer.subscription.updated) had no job to process it; re-enqueued (1 of 3)`.
Any give-up is worth an alert: a member's payment, renewal or cancellation
has not been applied.

The hourly membership reconcile (#3304,
[memberships.md](memberships.md#reconciling-memberships-with-the-provider))
emits one event per run, from
[`reconcile_worker.ex`](../lib/kiln_cms/billing/reconcile_worker.ex), once
billing is configured. Not in `KilnCMSWeb.Telemetry.metrics/0` either.

| Event | Emitted when | Measurements | Metadata |
|-------|--------------|--------------|----------|
| `[:kiln_cms, :billing, :reconcile]` | A reconcile run finished (also one that found nothing to check, or whose org failed before it raised) | `checked`, `changed` (state applied), `unchanged` (the provider reports what the row holds), `ignored` (not applied: the provider does not know the subscription, its status is unknown, a newer event was already applied, or the account was erased), `failed` (a provider or transport error, or a write that raced a webhook; tried again after about an hour), `backlog` (due rows the 100-per-site limit left for a later run) | none |

The same counts are logged once per run that checked anything,
`billing reconcile: checked 3, changed 1, unchanged 1, ignored 1, failed 0, backlog 0`,
at `warning` when a row failed or was newly warned about and at `info`
otherwise.

A row that could not be brought up to date logs its own warning, for example
`billing reconcile: the provider does not know subscription "sub_…" of membership …`,
when its answer differs from the last one, and then at most every 7 days while
it stays the same; in between it is logged at `debug` (#3878). Don't alert on
those lines repeating every hour. What to watch instead:

| Signal | What it means |
|---|---|
| `failed` above 0 in several runs in a row | The provider is failing, or refuses the credentials. On a single-site install an outage shows as `failed` 3, since that site's turn ends there |
| The warning `billing reconcile: stopped early, with 4 more organization(s) not reached. …` | The run ended before every site was swept: refused credentials, an outage across sites, or the 20-minute limit. The rest of the line says which |
| The warning `billing reconcile: skipped, no membership is checked until this is fixed: …` | Billing is set up, but a credential can't be read, so runs check nothing and emit no event. The line names the secret and the reason; it comes when the reason changes, then about once a day per node ([what to do](memberships.md#when-the-reconcile-cannot-read-its-credentials)) |
| The warning `billing webhook: refused with 404, provider events are not received until this is fixed: …` | The same cause, met by a provider's delivery: events are refused and have to be resent from the provider's dashboard once it is fixed. It has its own once-a-day limit per node |
| `ignored` staying above 0 | Rows only an operator can settle. A settled answer stands for about 6 hours, so each such row counts in about one run in six ([how to list them](memberships.md#see-what-the-reconcile-found)) |
| `backlog` staying above 0 | A site has more due rows than its runs get through. Rows an early stop left out are not counted in it |
| The job fails with `billing reconcile incomplete for orgs […]` | A site's rows could not be read, or a check could not be saved. The error gives the sites' ids, and a log line at `error` gives the cause |

## Read-back checks

Where an admin approved a page address, Kiln looks at a consumer's page after
its webhook is answered
([webhooks.md](webhooks.md#check-that-the-page-really-changed)). Each check
emits one event when it ends:

| Event | When | Measurements | Metadata |
|---|---|---|---|
| `[:kiln_cms, :readback, :settled]` | A check ended, however it ended. Once per check | `count` (1), and `elapsed_ms` only when the page was verified | `kind` (`publish`, `update`, `withdraw`), `state` (below), `org_id` |

`state` is `verified`, `stale`, `unreachable`, `unsupported`, `not_delivered`,
`superseded`, or `no_answer` for a check that ended before any look was
finished. `elapsed_ms` runs from the change to the look that saw it, the
longest it can have taken. A check that ended any other way has no time, so it
never counts as a slow one.

Exported as the counter `kiln_cms.readback.settled.count`, tagged `kind` and
`state`, and the distribution `kiln_cms.readback.settled.elapsed_ms`, tagged
`kind`. Neither carries the site. The count worth an alert is
`kind="withdraw", state="stale"`: a page that still showed a withdrawn document
two hours after its site acknowledged the withdrawal. Kiln sends no notice of
its own for that; it is on the document's
[governance page](governance-dashboard.md). `superseded` is ordinary.

## Where the metrics go

The matching `Telemetry.Metrics` definitions live in
[`KilnCMSWeb.Telemetry.metrics/0`](../lib/kiln_cms_web/telemetry.ex): a
`distribution` for each duration and a `counter` for each event, tagged by
`kind`/`action`/`result`. They have exactly two consumers, and **a stock
production install has neither**:

| Consumer | Where | When |
|---|---|---|
| LiveDashboard **Metrics** page | <http://localhost:4000/dev/dashboard/metrics> | Development only. The route is compiled out with `dev_routes`, and a `:prod` release refuses to boot with that flag on. In-memory, only while the page is open. |
| Prometheus exporter ([`KilnCMSWeb.Metrics`](../lib/kiln_cms_web/metrics.ex)) | `GET /metrics` on its own port, default `127.0.0.1:9568` | Any environment, **only when `KILN_METRICS_ENABLED` is on** (#1362). Off by default. |

With the exporter off, `:telemetry.execute/3` dispatches to an empty handler
list, exactly as it always has. Adding a `counter(...)` or `distribution(...)`
to the list documents an *intent* to measure; it only becomes a signal on a
deployment whose operator turned the exporter on and scrapes it. This is why #678
was withdrawn: its threat-model note claimed a refusal counter "can be alerted
on" when it was visible nowhere.

So **anything that must reach every operator still goes through `Logger`**
(stdout, so the platform's log viewer) **or `Sentry.capture_message/2`**,
whether or not the exporter is on:

- [`KilnCMSWeb.TenantRefusalAlert`](../lib/kiln_cms_web/tenant_refusal_alert.ex)
- [calendar re-query coalescing](#calendar-re-query-coalescing-1336)
- `KilnCMS.Mail.RelayAlert`

A metric complements those alerts. It never replaces one. Note that plain
`Logger.warning` does **not** reach Sentry.

## Prometheus and Grafana

### Turning it on

```bash
KILN_METRICS_ENABLED=true   # starts the reporter and the listener
KILN_METRICS_PORT=9568      # default
KILN_METRICS_BIND=loopback  # default; `all` for a scraper on a private network
KILN_METRICS_TOKEN=…        # optional; required as `Authorization: Bearer …` when set
```

The exporter is [Peep](https://hexdocs.pm/peep). It aggregates as events
arrive: counters and gauges are kept as numbers, and distributions go into
log-spaced histogram buckets with about 10% relative error. Its memory is set by
the number of series, not by traffic. A node that nobody scrapes does not grow.

### Exposure

A scrape reveals traffic shape, editorial volume and your route table, so
`/metrics` is **not** a route on the public endpoint. It gets its own listener:

- **Nothing to hide at the proxy.** Blocking the path at a reverse proxy or CDN
  would be one more rule to get wrong, and here there is nothing to block.
- **The pipeline is skipped.** A scrape never passes through host-based tenant
  resolution, sessions or rate limiting.
- **Scrapes don't skew the numbers.** A scrape never appears in the `phoenix.*`
  latency it is reporting.

| Deployment | Setting | Why |
|---|---|---|
| Scraper or agent on the same host / in the same pod (Grafana Alloy, a Prometheus sidecar) | `KILN_METRICS_BIND=loopback` (default) | Nothing off-box can reach it. Scrape `127.0.0.1:9568`, not `localhost`, which may resolve to `::1`. |
| Scraper on a private network (docker compose network, Fly 6PN, k8s pod IP) | `KILN_METRICS_BIND=all` | Do **not** publish the port. None of the one-click templates do. On Fly, `[metrics] port = 9568, path = "/metrics"` in `fly.toml` scrapes it over 6PN. |
| Anything that can't be kept off a shared network | `KILN_METRICS_BIND=all` + `KILN_METRICS_TOKEN` | The token is compared in constant time. Send it as the request's only `Authorization` value, `Bearer <token>` with the scheme in any case (#2632). A missing or wrong token, or a second `Authorization` value, gets `401`. |

`KILN_METRICS_BIND=all` without a token logs a warning at boot rather than
refusing to start. Some platform scrapers (Fly's) cannot send a header, and on
a private network the port itself is the control.

A Prometheus scrape job with a token:

```yaml
scrape_configs:
  - job_name: kiln_cms
    authorization: { type: Bearer, credentials_file: /etc/prometheus/kiln_metrics_token }
    static_configs:
      - targets: ["kiln:9568"]
```

### Names, labels and cardinality

A metric name is its dotted name joined with `_`. For example,
`kiln_cms.editor.save.duration` becomes the histogram
`kiln_cms_editor_save_duration_bucket` / `_sum` / `_count`, in **milliseconds**.
Counters carry no `_total` suffix.

Every label is bounded:

- **No metric carries** an org id, a content id, a user or a slug.
- **`route`** is the router pattern (`/api/content/:type/:slug`), never the
  request path.
- **`queue` and `worker`** are Oban's. `queue` includes one
  `backup_dir_<id>` per backup directory the nodes have reported (one on a
  shared volume, one per host otherwise; see
  [backups.md](backups.md#which-node-runs-a-step)).
- **`result`, `status`, `surface`, `mode`, `action`, `event`, `class`,
  `scope` and `reason`** are small enumerations.
- **`cache`** names one of Kiln's own Cachex instances, a fixed set.
- **`enforced` and `read`** are booleans, exported as `"true"` or `"false"`.
- **The content-type label (`type`, `kind`)** keeps a compiled type's name but
  folds every admin-defined type into `dynamic`. Admin-defined types are
  per-org, so on a multi-tenant host they have no ceiling. The one `kind` that
  is not a content type is on `kiln_cms_backups_notice_failed_count`, where it
  is the notice's kind (`retention` or `held_deleted`).

`test/kiln_cms_web/metrics_test.exs` rejects an unbounded tag, and a tag that
is not a valid Prometheus label name: the exporter writes a tag's name into the
scrape as is, and one invalid name makes Prometheus reject the whole scrape.

### Useful panels

- **Headless API latency, p95 by route:**
  `histogram_quantile(0.95, sum by (le, route) (rate(phoenix_router_dispatch_stop_duration_bucket{route=~"/api/.*"}[5m])))`.
  This is the series behind the SLO table in
  [`performance.md`](performance.md#slo-targets).
- **Editor save latency, p95 by content type:**
  `histogram_quantile(0.95, sum by (le, kind) (rate(kiln_cms_editor_save_duration_bucket[5m])))`.
- **Publish throughput and error rate:** `rate(kiln_cms_editor_publish_count[5m])`, split
  by `result`.
- **Cache hit rate:** `sum(rate(kiln_cms_cache_content_count{result="hit"}[5m])) / sum(rate(kiln_cms_cache_content_count[5m]))`.
- **Pool pressure:** p95 of `kiln_cms_repo_query_queue_time`. When it rises,
  `POOL_SIZE` is too small (see "Oban queues & pool sizing" in [`performance.md`](performance.md)).
- **Oban failures:** `sum by (queue, worker) (rate(oban_job_exception_count[5m]))`.
- **Search budget cuts, killed against returned:**
  `sum(rate(kiln_cms_search_budget_cut_killed[15m]))` beside
  `sum(rate(kiln_cms_search_budget_cut_returned[15m]))`. Each killed section that
  was mid-query is one database reconnect. When `killed` stays high next to
  `returned`, the queries in flight at the deadline outlast `cut_grace`
  ([Search budget cuts](#search-budget-cuts)). Pick an alert threshold from your
  own traffic: there is no default.
- **Stale bearer tokens, the `KILN_API_REJECT_INVALID_BEARER` removal gate:**
  `max_over_time(kiln_cms_api_invalid_bearer_count{enforced="false",read="true"}[<release window>]) > 0`
  (any result means stale tokens still reached public reads; no result means none
  did), with
  `sum by (enforced, read, reason, surface) (max_over_time(kiln_cms_api_invalid_bearer_count[<release window>]))`
  for sizing. Gate on whether a series exists, not on `increase()`: a series is
  created by its first event and the first scrape already reads `1`, so
  `increase()` misses the first event of every label set after each restart.
  `enforced="true"` counts the `401`s (and `/ws/gql` and `/ws/bridge` refusals)
  actually served. A `surface="bridge"` series can include a valid user JWT
  pasted into a bridge `api_key`, which that socket never accepts: the fix is
  to give the bridge a preview token or an API key, not to keep the flag.
  `enforced="false"` comes only from an instance that set the variable to
  `false`, so it is zero by construction everywhere else. The counter lives in
  the node's memory and starts again from zero on every deploy or restart.
  Whatever was counted after the last scrape before a restart is lost, and nothing is counted at all unless
  `KILN_METRICS_ENABLED` is on.

The same definitions feed LiveDashboard in development, so adding a metric needs
no change to the exporter.

## Calendar re-query coalescing (#1336)

`KilnCMSWeb.CalendarLive` collapses a burst of `:calendar_changed` broadcasts
into one window re-query — the first message arms a fixed 100ms window, the
re-query runs when it closes — and emits `[:kiln_cms, :calendar, :requery]`
carrying how many messages each re-query answered. That window replaced a
`receive ... after 0` mailbox drain, which only coalesced messages already
queued and so re-queried once per write through a sequential bulk import
([#1336][]).

[`KilnCMS.CMS.CalendarRequeryMonitor`](../lib/kiln_cms/cms/calendar_requery_monitor.ex)
is what makes it readable without a metrics stack: it attaches a real handler
and logs one aggregated line per org per minute, **only when a calendar
actually re-queried** — an idle deployment stays silent.

With the [exporter](#prometheus-and-grafana) on, the same event is also the
histogram `kiln_cms_calendar_requery_messages`. It has no labels, so it
aggregates across orgs. The log line stays either way: it is the per-org view,
and it is the one that reaches an operator who doesn't run Prometheus.

```
calendar re-query coalescing, last 60s (#1336 — a high re-queries count with
mean near 1 is coalescing being defeated):
  org=0000…0001 re-queries=412 messages=498 mean=1.21 max=4
```

Reading it, during a bulk import or a release go-live with a calendar open:

| What you see | What it means |
|---|---|
| `mean` comfortably above 1 | Coalescing is working — each re-query answered several writes. |
| `mean` near 1 **with a high `re-queries`** | Coalescing is being defeated: one re-query per write. #1336's failure mode; with the window in place `re-queries` cannot exceed ten a second per open calendar, so seeing this means it regressed. |
| `mean` 1.0 with `re-queries` of 1–2 | Nothing. A lone editorial change looks exactly like this. |

The pairing matters: the mean alone is not evidence, because a quiet
deployment and defeated coalescing both sit at 1.0. It is the *volume* alongside
it that separates them.

Deliberately **no threshold alert**. Choosing "mean below X over Y re-queries
is broken" would bake in a constant picked from argument rather than
measurement. Read a real burst first; a threshold belongs in a follow-up
informed by those numbers.

Disable with:

```elixir
config :kiln_cms, KilnCMS.CMS.CalendarRequeryMonitor, enabled: false
```

[#1336]: https://github.com/The-Verscienta/kiln_cms/issues/1336

## Health & readiness probes (issue #56)

Three HTTP probes back the container healthcheck and external monitoring:

| Probe | Purpose | Body | Status |
|-------|---------|------|--------|
| `GET /live` | **Liveness** — the Docker `HEALTHCHECK` (restart trigger) probes this | `OK` | 200 iff the endpoint is serving; **no** DB check. 503 until search has warmed up after boot |
| `GET /up` | **Readiness** — for a load balancer / uptime monitor routing traffic | `OK` | 200 if the DB answers `SELECT 1`, else 503. 503 until warm, like `/live` |
| `GET /ready` | Readiness+ — for monitoring/alert sinks | JSON | 200 when the DB is reachable and search is warm, else 503 |

**Use `/live`, not `/up`, for anything that RESTARTS the app.** `/up` returns
503 on a database outage, and restarting the app cannot fix an unreachable
database — it only restart-storms the replicas exactly when the platform is
already degraded (#816). `/live` returns 200 while the process is serving,
regardless of the database, so a restart-triggering healthcheck only fires when
the process itself is wedged. `/up` and `/ready` stay DB-coupled on purpose:
that is the signal a load balancer wants when deciding whether to *route* here.

`/ready` returns a machine-readable snapshot:

```json
{
  "status": "ok",
  "db": "ok",
  "search": "ok",
  "oban": { "available": 0, "retryable": 0, "backlog": 0 }
}
```

- `db` — `"ok"` when `SELECT 1` succeeds, `"error"` otherwise (drives the 503).
- `search` — `"warming"` from boot until `KilnCMS.Search.Warmup` has run its
  first search through the embedding and reranker servings, then `"ok"` for
  the life of the node (also drives the 503; see *Health endpoints* in
  [`deploy.md`](deploy.md)).
- `oban.available` / `oban.retryable` — jobs queued to run now or awaiting a
  retry; `backlog` is their sum. Counted straight from `oban_jobs`, so the probe
  works without any Oban Pro/Met dependency.

Both probes live in
[`KilnCMSWeb.HealthController`](../lib/kiln_cms_web/controllers/health_controller.ex).

### Alert rules

Point an uptime monitor and/or Prometheus blackbox/JSON exporter at these and
alert on:

- **Database connectivity** — `GET /up` returns non-200 for > 1 min, **or**
  `/ready` reports `db != "ok"`. Page immediately: the app cannot serve content.
- **Oban queue depth** — `/ready` `oban.backlog` stays above a threshold
  (e.g. > 100 jobs for > 5 min). A climbing backlog means workers can't keep up,
  so emails, webhooks, search indexing, and image variants fall behind. Warn at
  100, page at 1000 (tune to traffic).
- **Readiness flapping** — repeated `/ready` 503s indicate an unstable DB
  connection (pool exhaustion, failover) even when liveness recovers.

A minimal Prometheus rule sketch (via a JSON exporter scraping `/ready`):

```yaml
- alert: KilnCMSDatabaseDown
  expr: probe_success{job="kiln_cms_ready"} == 0
  for: 1m
  labels: { severity: critical }
- alert: KilnCMSObanBacklogHigh
  expr: kiln_cms_oban_backlog > 1000
  for: 5m
  labels: { severity: warning }
```

With the [exporter](#prometheus-and-grafana) on, two more come straight from
`/metrics` and need no JSON exporter:

```yaml
- alert: KilnCMSObanJobsFailing
  expr: sum by (queue) (rate(oban_job_exception_count[10m])) > 0.1
  for: 10m
  labels: { severity: warning }
- alert: KilnCMSDbPoolSaturated
  expr: histogram_quantile(0.95, sum by (le) (rate(kiln_cms_repo_query_queue_time_bucket[5m]))) > 50
  for: 10m
  labels: { severity: warning }
```

Two more watch the security gates described above:

```yaml
- alert: KilnCMSAdminAllowlistUnreadable
  expr: sum(rate(kiln_cms_admin_allowlist_refused_count{reason="unavailable"}[5m])) > 0
  for: 5m
  labels: { severity: critical }
- alert: KilnCMSCrawlerDnsFailing
  expr: sum(rate(kiln_cms_crawler_verification_lookup_count{result=~"timeout|error"}[15m])) / sum(rate(kiln_cms_crawler_verification_lookup_count[15m])) > 0.5
  for: 30m
  labels: { severity: warning }
```

The first means a site's console and sign-in are answering `503` because
its [admin allowlist](admin-allowlist.md) can't be read. The second means the
node can't reach its DNS resolver, so search-engine claims stay unverified
([bot-budgets.md](bot-budgets.md#check-that-a-node-can-verify-crawlers)).

The thresholds are placeholders. Set them from a week of your own traffic.

## Request log lines for token links

Phoenix writes two lines per request at `:info`, the production level:
`GET <path>` when it starts and `Sent <status> in <duration>` when it ends.
Several links carry their credential in the path: a magic sign-in link, a
password reset, an account confirmation, a site invitation, a sign-in unlock,
a preview link and a newsletter confirm or unsubscribe link. Whoever reads
the log could follow one of those as it is written there, and
`:filter_parameters` cannot help, because it filters params maps, never a
path. So for those paths the start line shows the credential as `[FILTERED]`
(#2449):

```text
GET /magic_link/[FILTERED]
GET /auth/invite/[FILTERED]
POST /newsletter/unsubscribe/[FILTERED]
GET /fr/magic_link/[FILTERED]
Sent 200 in 4ms
```

Every other request logs exactly as Phoenix logs it. The redacted start line
is written by `KilnCMSWeb.RequestLog` (the endpoint's `Plug.Telemetry` `log:`
callback) instead of by Phoenix, from the request process, so it carries the
same `request_id` metadata as the `Sent` line that follows it, which Phoenix
still writes. A log query that joins the two lines on `request_id` keeps
working.

Which paths count is read off the router (`KilnCMSWeb.RequestRedaction`), not
kept as a list: a route whose parameter name contains `token` or `secret`
(`:token`, `:invite_token`, `:unlock_token`) is a credential route, so a token
route added later, by the core or a plugin, is covered the day it is added.
The match deliberately errs toward redacting:

- **Locale prefixes.** The line is written before the locale prefix is
  stripped, so a route is matched at the first segment and at the second,
  whatever locales are configured. `/fr/magic_link/<token>` is caught, and so
  is a path that only looks like a token route one segment in:
  `/products/magic_link/old-page` logs as `/products/magic_link/[FILTERED]`.
- **Trailing segments are kept.** A mangled link logs as
  `/magic_link/[FILTERED]/x`.
- **Every matching route applies.** `/preview/release/<token>` matches both
  `/preview/:token` and `/preview/release/:token`, so it logs as
  `/preview/[FILTERED]/[FILTERED]`.
- **Empty segments are dropped**, as the router drops them: `//magic_link/<token>`
  logs as `/magic_link/[FILTERED]`.

An odd `[FILTERED]` on a path that is not a token link is the cost of never
logging one that is.

### Params, socket connects and LiveView mounts

Phoenix writes params maps through `:filter_parameters`, which Kiln
compiles at boot from its own list (`config :kiln_cms, :filter_parameters`
in `config/config.exs`) plus every installed human-verification provider's
field (#2508): a request's `Parameters:` line at `:debug`, and at
`:info` every socket connect's params and every channel join and LiveView
mount. A key that *contains* a listed string is written as `[FILTERED]`,
case-sensitively. Besides passwords and the human-verification fields, the
list holds the keys Kiln's sockets and links take a credential under:
`token`, `secret`, `authorization`, `Authorization`, `api_key`, `unlock`.
It also holds `email` (#3843), so a visitor's or user's address is not
written either. Being a substring match, it masks every key with `email` in
it, `notify_emails` and `email_verified` among them.

```text
CONNECTED TO KilnCMSWeb.CollabSocket in 1ms
  Parameters: %{"token" => "[FILTERED]", "vsn" => "2.0.0"}
```

An overlay that replaces Kiln's list gets any of these it drops added back
at boot. One that sets `config :phoenix, :filter_parameters` itself keeps
its own list as it is, so at boot `KilnCMS.Config.Redaction` checks them
and reports any it misses through `KilnCMS.Config.Report` (Sentry source
`filter_parameters`):

```text
config :phoenix, :filter_parameters does not filter token, api_key: socket and request logs can carry these credentials. Add them to the list.
```

The message names the list that is in use: Phoenix's own, as above, when an
overlay sets it, else `config :kiln_cms, :filter_parameters` (which only
misses a key when it is a `{:keep, ...}` list; a plain one gets it added).

If the router cannot be read to build the route patterns, redaction fails
closed. Each failed attempt logs at `error`:

```text
request path redaction could not read the router (...); every request path is logged as /[FILTERED] until it can
```

Until then every start line is `GET /[FILTERED]` (with the request's own
method). The next request at least 30 seconds after a failure tries again. While that lasts, no path is
recorded in the [404 list](data-flows.md#404-capture-472) either.

## Job log lines

Kiln logs each background job's start, stop and exception through its own
handler, `KilnCMS.Jobs.Logger`, attached at boot in place of Oban's default
logger (#3668). Oban's logger wrote every job's `args`, so each outgoing mail
job put its recipient's address and subject into the production log at
`info`, and into any log drain behind it. Kiln's handler writes the same
events in the same JSON shape (`"source":"oban"`, under the `[:oban]` logger
domain) and keeps only:

- `event` (`job:start`, `job:stop` or `job:exception`), and the job's
  `worker`, `queue`, `id`, `attempt` and `max_attempts`;
- on `job:start`, `system_time`; on `job:stop` and `job:exception`, `state`,
  `duration` and `queue_time` (microseconds);
- on `job:exception`, also `error_kind` and `error`: the exception's banner, with
  email addresses replaced by `<redacted>`, cut to 1,000 characters. The
  message of an exception that exists to quote a term (a `MatchError`, a
  `CaseClauseError`, a `WithClauseError` and the like) and of a `throw` is
  withheld, the arguments of a `FunctionClauseError` and the map of a
  `KeyError` are dropped, since in a job those are its arguments.

`args`, `meta`, `tags` and the job's stored `errors` are never written.
Start and stop lines are logged at `info`, exception lines at `warning`, so a
failure stands out. Oban's notifier, peer, plugin, queue and stager events
carry no job arguments and are logged as Oban logs them.

If you parse these lines: `args`, `meta` and `tags` are gone, `error_kind`
is new, and exception lines moved from `info` to `warning`. Lines that an
earlier release already wrote keep the addresses; rotate or purge old logs
if that matters to you. The job row in `oban_jobs` still holds the
recipient, because the mail delivery panels need its domain
([Job args retention](data-flows.md#job-args-retention)).

## Error tracking (Sentry)

Crashes and unhandled exceptions are reported to [Sentry](https://sentry.io) when
a DSN is configured. **It is a no-op unless `SENTRY_DSN` is set** — dev, test,
and `mix precommit` never reach out, so there is nothing to stub or disable
locally.

Wiring (all gated on the DSN):

- **Capture** — `Sentry.LoggerHandler` is attached in
  [`KilnCMS.Application.setup_observability/0`](../lib/kiln_cms/application.ex)
  only when `SENTRY_DSN` is present. It turns process crashes (with their
  stacktraces) into Sentry events.
- **Request context** — `Sentry.PlugContext` in
  [the endpoint](../lib/kiln_cms_web/endpoint.ex) attaches the request method,
  URL, and **scrubbed** headers/params to any event raised while handling a
  request. We deliberately do **not** use `Sentry.PlugCapture`: on Bandit (this
  app's webserver) it double-reports.
- **Credentials in URLs** — the request URL is recorded with the secret path
  segments of a token link and the credential query parameters as
  `[FILTERED]` (`KilnCMSWeb.SentryScrubber.scrub_url/1`, the same route rule as
  the [request log](#request-log-lines-for-token-links)), and so is a `Referer`
  header. `KilnCMS.SentryFilter` applies the same redaction before an event is
  sent, and to a crash report's `genserver_state` and `last_message`: every
  URL, quoted path or query string in them, and every quoted value under a
  credential-named key (`token: "…"`, `"token" => "…"`).
- **Background jobs** — Oban job failures are captured via Sentry's built-in
  integration (`config :sentry, integrations: [oban: [capture_errors: true]]` in
  `config/config.exs`), which puts the job's `args` and `worker` in the
  event's `extra`. `KilnCMS.SentryFilter` drops from `extra.args` what a job
  must not send out: a mail job's message (#1843), and the submitted form
  data, autoresponder address or automation payload of the workers
  `KilnCMS.Jobs.PrivateArgs` registers (#2992). For those workers it also
  drops every stack frame's variables, which can quote the same data. A
  backup step (`KilnCMS.Backups.StepWorker`) loses its frames' variables
  too, since they can hold the plaintext of a backup it is encrypting; its
  args stay. See
  [Job args retention](data-flows.md#job-args-retention). Since #3668 it
  also drops the recipient (`to`) and `subject` of every job's
  `extra.args`, the same keys `KilnCMS.Mail` forgets of a skipped mail job,
  so a failing mail job no longer sends its recipient's address to Sentry.
- **Transport** — the default `Sentry.FinchClient`. Finch is already in the tree
  via Req, so no extra HTTP client (e.g. hackney) is pulled in.
- **Source context** — `mix sentry.package_source_code` runs in the
  [Dockerfile](https://github.com/The-Verscienta/kiln_cms/blob/main/Dockerfile) so stack frames in the Sentry UI show the
  surrounding code.

Environment variables:

| Variable | Effect |
|----------|--------|
| `SENTRY_DSN` | Enables Sentry. Unset = fully disabled. |
| `SENTRY_ENV` | Environment tag (defaults to the `MIX_ENV`, e.g. `prod`). |
| `RELEASE_VSN` | Tags events with the release version (set automatically in a release). |

Send a test event after deploying with `bin/kiln_cms eval "Sentry.capture_message(\"test\")"`.

## Distributed tracing (OpenTelemetry)

Request/query/job spans are exported over OTLP to any OpenTelemetry collector
(Grafana Tempo, Honeycomb, Jaeger, Datadog, etc.). **It is a no-op unless
`OTEL_EXPORTER_OTLP_ENDPOINT` is set** — without it the instrumentation is never
attached and no spans are created, so dev/test/precommit pay nothing.

When enabled (`config/runtime.exs` flips `:otel_enabled` and the exporter on),
[`KilnCMS.Application.setup_observability/0`](../lib/kiln_cms/application.ex)
attaches:

- **`OpentelemetryBandit`** — the root HTTP server span.
- **`OpentelemetryPhoenix`** (`adapter: :bandit`, `liveview: true`) — router
  dispatch and LiveView lifecycle spans, as children of the Bandit span.
- **`OpentelemetryEcto`** (`[:kiln_cms, :repo]`) — a span per DB query. SQL text
  is included (`db_statement: :enabled`); it is safe because Ecto sends values as
  bound parameters rather than inlining them into the statement.
- **`OpentelemetryOban`** — a span per background job, trace-linked to the
  request that enqueued it.

Spans pass through `KilnCMSWeb.RedactingSpanProcessor` when they start. It
rewrites the URL attributes the HTTP instrumentation records: `url.path` with
the secret segments of a token link as `[FILTERED]` (the same route rule as the
[request log](#request-log-lines-for-token-links)), the credential parameters
of `url.query`, and both in `url.full`, `http.target` and `http.url`. A value
it cannot redact is replaced with `[FILTERED]`.

`config/runtime/observability.exs` lists it first in
`config :opentelemetry, :processors`, ahead of the batch processor, so no
other processor or exporter sees a span before it is redacted. An overlay that
changes the processors must keep it first and must not set
`:span_processor`, which replaces the whole list. With tracing on, a boot
check reports either mistake through `KilnCMS.Config.Report` (Sentry source
`opentelemetry_processors`).

Environment variables (the standard OTel set):

| Variable | Effect |
|----------|--------|
| `OTEL_EXPORTER_OTLP_ENDPOINT` | Collector URL, e.g. `http://otel-collector:4318`. Enables tracing. |
| `OTEL_EXPORTER_OTLP_PROTOCOL` | `http_protobuf` (default) or `grpc`. |
| `OTEL_SERVICE_NAME` | Service name in traces (defaults to `kiln_cms`). |
| `OTEL_EXPORTER_OTLP_HEADERS` | Auth headers for hosted collectors, e.g. `x-honeycomb-team=…`. |

Sentry can also act as the tracing backend via its OpenTelemetry span processor;
this wiring keeps traces vendor-neutral (plain OTLP) instead, so the collector
choice stays independent of error tracking.
