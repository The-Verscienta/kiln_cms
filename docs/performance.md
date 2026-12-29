# Performance: SLOs, tuning, and load checks

KilnCMS serves public content as **server-rendered HTML** (`KilnCMSWeb.ContentController`)
plus headless **fired artifacts** (`KilnCMSWeb.ArtifactController`). This doc records the
target SLOs, the knobs that hit them, and how to run a basic load check. It complements
[`observability.md`](observability.md) (telemetry events) and the production hardening
checklist in the [README](https://github.com/The-Verscienta/kiln_cms/blob/main/README.md).

## SLO targets

| Surface                                    | p95 target | Baseline (see [below](#baseline)) |
| ------------------------------------------ | ---------- | --------------------------------- |
| Public HTML — cache **hit**                | < 50 ms    | 1.7–10.4 ms                       |
| Public HTML — cache **miss**               | < 250 ms   | not yet measured                  |
| Headless API — fired artifact (`GET /api/content/:type/:slug`) | < 50 ms | 2.7–7.4 ms |
| Editor autosave                            | < 500 ms   | not yet measured                  |
| Publish response                           | < 2 s      | not yet measured                  |

These are origin-side targets (excluding network/CDN). The delivery path is designed so the
**hit** path does no database work — see below. The headless-API row is the v1.0 success
metric "headless API p95 under 50 ms" (#1546).

## How the targets are met

- **Cache-hit delivery does no DB work.** The cached payload carries the record, the
  media-enriched blocks (resolved `srcset`), and the locale `translations` list, so a hit
  issues zero queries (`KilnCMS.Cache`, `ContentController.payload/3`). Every lookup is
  emitted as `[:kiln_cms, :cache, :content]` telemetry, tagged `hit`, `miss`, `coalesced`
  (the request found no entry and was served by another caller's in-flight read — the shape
  a stampede is made of, so a spike here is the signal, not a healthy hit rate) or `error`
  (the fetch failed and the caller recomputed outside the per-key deduplication; a sustained
  rate here means every concurrent request is hitting the database at once).
- **CDN offload.** Published HTML sends `Cache-Control: public, max-age=60,
  stale-while-revalidate=300`, a weak content `ETag` (`W/"…"`), and
  `Vary: Accept-Language`. The tag is weak because it names what the page is
  built from, not its bytes, and because Bandit does not compress a response
  that carries a strong `ETag`: with a weak one, a page goes out gzipped (or
  `deflate`d) to a client that sends `Accept-Encoding` (#2766).
  `If-None-Match` is compared the weak way (RFC 9110): the tag with or without
  its `W/` (a compressing CDN may add or keep it), the tag anywhere in a
  comma-separated list, or `*` gets a bodyless `304`; anything else gets the
  page. The URL is the whole cache key: a public page,
  the blog and event indexes (`/<plural>/index.json` too), the stock home and
  a form's page and embed take their language from the path prefix, or the
  site's default without one, never from the visitor's session (#2595). Kiln
  does not read `Accept-Language` for these; the `Vary` header is kept
  unchanged. The `ETag` names the URL's language
  as well as the record's, so `/fr/x` and `/x`, which can be answered by one
  English record in two different chromes, never `304` each other. The `ETag`
  also names the running build
  (`KilnCMSWeb.BuildFingerprint`: the code of Kiln, its overlay and plugins,
  the version of every application they depend on, and the asset manifest), so a deploy
  that changes markup is not `304`ed to a client holding the old page. Nodes
  of one image agree; during a rolling deploy the tag flips between old and
  new nodes until it finishes. A markup change made only by runtime
  configuration does not move it. Beyond the record's own columns, the tag
  folds in everything else the page is built from, so a `304` only ever
  validates the page that would be rendered now (#2765):
  - **The cached delivery payload.** A hash of the whole payload: the blocks
    with fragments expanded, media resolved (alt text, `srcset`, dimensions,
    focal point) and forms embedded; the published sibling translations
    behind the hreflang links and the language switcher; fields inherited
    along a locale fallback chain; bylines; the author; and the category an
    SEO pattern can name. None of these moves the page's `updated_at`; each
    has a write that drops the payloads it affects, and the next build hashes
    differently. That covers a fragment's republish, a media edit, a form edit,
    a sibling translation's publish, a category rename (that site's
    payloads, because the `[category]` SEO token can put the name in the
    `<title>`) and a change to a user's display name (every site's payloads,
    because it is the byline fallback and the JSON-LD `author`). A save that
    leaves a name unchanged drops nothing, and neither does a tag or tag
    group rename: no delivered page shows a tag. The hash is taken once when
    the payload is built and stored with it, so a cache hit pays nothing for
    it, and two builds of unchanged data hash the same, so a rebuild on its
    own (a TTL expiry, a flush) does not move the tag. It covers more than
    the page shows (whole sibling records, the author's record), which can
    cost a `200` where a `304` would have done, never a stale `304`.
  - **The header and footer menus**, as the page renders them. A menu item
    that links to a page shows that page's current published path, and drops
    out when the page is unpublished; neither touches the page the menu sits
    on. Menu trees are cached for 5 minutes, so after a linked page is
    renamed or unpublished, revalidations get a `200` once that entry
    expires.
  - **The site's base URL**, as the request renders it
    (`KilnCMSWeb.Tenant.base_url/1`: its custom domain if it has one, else
    `PUBLIC_BASE_URL` for the default site, else its subdomain of
    `TENANT_BASE_HOST`). Canonical, hreflang and Open Graph URLs are built
    from it, so a change to the site's slug or custom domain moves every
    page's tag (it also moves the head generation below), and a node that still renders the
    old URLs (a host lookup it cached before the change) does so under the
    old tag, never under the new one (#3194).
  - **The site's head generation**, a token moved on every node by a save of
    branding, code injection, feed settings or a menu; any write to a content
    type or one of its fields (feed and calendar links and the type's label
    come from the type registry, not the page); a save of the site's
    locale fallback settings (they decide the language switcher); and a
    change to the site's slug or custom domain. Each such
    save costs every page on the site one `200`; they are rare. A site with
    no such save since a node started carries a token that node drew at
    random, so without sticky sessions two nodes can tag one page
    differently until the next save, and a restart moves the tag: extra
    `200`s, never a stale `304` (#2502).

  404s send `Cache-Control: no-store`. The in-BEAM cache is
  single-node, so a CDN in front is what absorbs a viral spike.
- **Flushing by hand.** Invalidation is automatic and precise on writes, so a
  manual purge is not part of publishing. For the states precise invalidation
  cannot see — a config change, a template deploy, an external source feeding a
  custom block — there is a **Flush delivery cache** button on `/editor/system`
  (admin-only) and `mix kiln.cache.flush` for local use (#483). Both clear the
  published-record cache *and* the fired-artifact cache: clearing one leaves the
  site serving half-stale. They leave each site's `<head>` and menus
  generation tokens and its last-known admin allowlist in place, because those
  live in a store no flush or eviction reaches (#2502): moving a token back
  would answer `304` to a browser holding a page with the old `<head>`. A
  flush moves a page's `ETag` only when the rebuilt payload differs from the
  one it replaced (#2765). Anything a block reads while the HTML renders,
  after the payload is built, is not in the tag, so a browser or CDN
  revalidating such a page still gets a `304` until something the tag covers
  moves: a deploy that changes the build, or one of the saves that move the
  head generation. Every
  request re-reads the database until the caches warm again, and on a
  multi-node deployment the purge reaches **every** node
  (#1138) — the count shown is from the node that served the request. On a
  release use
  `bin/kiln_cms rpc "KilnCMS.Cache.flush_delivery()"` — the `mix` task boots a
  second node that would clear its own empty caches and start draining
  production Oban queues on the way.
- **Publish returns before firing.** The publish transition enqueues a `Firing.FireWorker`
  (queue `:firing`) instead of rendering every surface inline, so the publish response isn't
  blocked on firing. Delivery falls back to a live render on miss; the artifact API answers
  `503` + `Retry-After` for the brief window before the artifact lands.
  - **One fire per document at a time, and a change during a fire is not lost** (#3360).
    A publish or edit saved while that document's fire is running queues a new fire behind
    it, and at most one waits. The same holds for Meilisearch indexing, the three embedding
    workers, shared-field sync, the locale-chain re-fire and oEmbed resolution. A job that
    starts while an older one for the same document runs snoozes for two seconds without
    using up an attempt. A job left `executing` by a node that died stops holding its
    document after the worker's timeout plus a minute, or after 15 minutes for a worker with
    none. A cache miss on an artifact or a sync read still joins a fire that is already
    running. The guard is a read before the run, so two nodes that start jobs for one
    document in the same instant can still overlap.
  - **The re-fire wave stays bounded** (#3632). When a document fires, `RefireWorker`
    re-fires the published documents that reference it, and their referrers in turn. A
    re-fired document passes the wave on only when its artifacts changed: they are read
    before the fire and compared with what it produces, so most waves end one hop out. No
    job runs more than four hops from the document that started the wave
    (`RefireWorker.max_hops/0`: the fragment depth of three, plus one). Fires and
    re-fires queued for one document deduplicate with no time window
    (`period: :infinity`), and re-fires run at `priority: 5` on the `firing` queue, so an
    editor's save (`FireWorker`, priority 0) goes first. A re-fire whose artifacts came out
    unchanged queues no block embeddings and no Meilisearch update. Upgrading stops new
    duplicates but leaves a backlog an older release queued. To clear it, cancel the queued
    re-fires; a document they would have fixed is re-fired by its next edit, or by
    `mix kiln.refire_all`:

    ```sql
    UPDATE oban_jobs SET state = 'cancelled', cancelled_at = now()
    WHERE queue = 'firing' AND state IN ('available', 'scheduled', 'retryable')
      AND worker = 'KilnCMS.Firing.RefireWorker';
    ```
- **A cache fill never outlives the save it raced.** `KilnCMS.Cache` holds published pages
  and payloads (60 minutes) and most site settings (5 minutes); `KilnCMS.Firing.Cache` holds
  compiled artifact bodies (60 minutes). Each node has its own.
  - A miss that read the database before a save committed, and stored after the save
    cleared the key, used to put the old value back for its whole lifetime. Since #3431
    every content-cache fill stores through `KilnCMS.Cache.FillGuard`: each clear (one key,
    a prefix, or the whole cache, on the saving node and on every node that receives a
    cluster message) leaves a mark, and a fill that began before a mark is served once and
    not stored. Expect
    `kiln_cms.cache.fill_discarded.count` with `cache="kiln_cms_content_cache"` to rise with
    your write rate. If the mark store is unavailable, content fills go uncached and read
    the database until it is back; they are never served stale.
  - A fire evicts the document's artifact on every other node, and an unpublish or purge
    evicts it on every node (#3433): the node that fired keeps the bodies it just stored,
    and the others refill from the database on their next read. Before 1.15.0 the other
    nodes served the old body for up to an hour. A read that refills the artifact cache
    while a fire commits is served once and not stored, as content fills are: expect
    `kiln_cms.cache.fill_discarded.count` with `cache="kiln_cms_firing_cache"` to rise
    with your re-fire rate.
  - A content write that changes what is published (publish, unpublish, archive, trash,
    expiry, or an audience or lock change on a live page) drops that page's cached record
    and HTML, and the site's sitemaps, `llms.txt` and feeds, on every node through
    `KilnCMS.Cache.ClusterBust`. Before 1.15.0 only the writing node dropped them, and the
    others served the old anonymous page, a page just made member-only included, for up
    to an hour. Re-fire waves still drop a referrer's cached page on their own node only,
    so a wave over thousands of documents cannot hold up other cluster busts.
  - A media write clears the content cache after its transaction commits, not inside it
    (#3432), so a page read during the write no longer caches the media as it was.
  - Cluster messages are best effort: a node that misses one (a partition, a restart at
    that moment) keeps its entries until their TTL.
- **Custom-field filters resolve against a cached registry** (#2357). A list read with
  `custom_filter`, `custom_sort` or `custom_where` (and a `filter[x]` / `sort=x` the API
  rewrites to one) looks its field names up in the site's field definitions. That lookup
  is cached per site and per type for 5 minutes (`KilnCMS.CMS.CustomFieldRegistry`), so
  a hot filtered list, or an anonymous `filter[typo]=1` that ends in a `400`, no longer
  pays one or two registry reads before the query. Every create, update or delete of a
  field or a dynamic content type drops the site's entries on every node once it commits,
  so the next request sees the change; the TTL only covers a missed cluster message.
  Which private fields a caller may name is still decided per request. A
  `filter[type_definition_id]` that names no live dynamic type of the site is read, not
  cached, so random ids cannot fill the cache. There is nothing to configure.
- **Analytics never block or exhaust the pool.** `track_view` and search-query recording —
  from the editor palette and from `GET /api/search` alike (`Search.record_query_async/3`;
  until #1712 the API wrote it inline, inside the request) — run on a bounded
  `Task.Supervisor` (`max_children: 100`); excess best-effort writes are dropped under a
  spike rather than queuing on the DB pool.
- **A search holds one connection at a time.** See [Search and the pool](#search-and-the-pool).
- **Bounded editor mounts.** The editor index, media library, content-editor media picker,
  related-content picker, and trash each load at most **500** rows (newest first) per mount.

## Oban queues & pool sizing

Workers are split by workload so a bulk publish or embedding backfill can't starve mail or
the cron triggers (`config/config.exs`):

```elixir
queues: [firing: 5, search: 5, mail: 3, newsletter: 3, billing: 3, media: 3, webhooks: 3,
         scheduling: 5, link_check: 3, federation: 3, push: 3, backups: 1, backup_steps: 1,
         occurrence_backfill: 1, billing_sweeper: 1, billing_maintenance: 1, backup_operations: 3,
         readback: 3, media_maintenance: 1, default: 10]
```

| Queue        | Workers                                                |
| ------------ | ----------------------------------------------------- |
| `firing`     | `FireWorker`, `RefireWorker`                           |
| `search`     | `EmbeddingWorker`, `BlockEmbeddingWorker`, `MeilisearchWorker` |
| `mail`       | `WorkflowMailWorker`, `Backups.ReportWorker` and `Backups.ReportMailWorker` (backup reports), `Readback.StillShownWorker` (tells admins a withdrawn page was still shown) |
| `media`      | `VariantWorker`, `AVWorker`, `AVStripWorker`, `StagedUploadCleanup` |
| `media_maintenance` | `Media.DeriveSweepWorker`: every hour, asks again for the poster, duration or variants of media whose job was lost to a storage outage ([media-pipeline.md](media-pipeline.md#after-a-storage-outage)), and for the metadata strip of held uploads. `Media.QuarantineReaper`: every hour, removes held uploads that can't be stripped. `Forms.FileSweepWorker`: every hour and after a deletion, deletes the files of form entries that are gone. All three check each store first and can wait up to 10 seconds on one that hangs, so they are apart from `media`, whose slots uploads need |
| `webhooks`   | `DeliveryWorker`, `Backups.PingWorker` (a backup schedule's ping URL) |
| `newsletter` | `SendWorker`, `MailWorker` (newsletter fan-out)        |
| `billing`    | `WebhookWorker` (inbound payment webhooks)             |
| `link_check` | `Links.CheckWorker` (outbound link checking, paced per domain) |
| `federation` | `Federation.DeliveryWorker`, `AnnounceWorker`, `ActorUpdateWorker` |
| `push`       | `Push.Worker` (Web Push)                               |
| `backup_steps` | `Backups.StepWorker`: one step of an in-app backup, concurrency 1 per node ([backups.md](backups.md#how-an-in-app-backup-runs-2218)) |
| `backup_dir_<id>` | `Backups.StepWorker`, `Backups.MarkerSyncWorker` and `Backups.OperationHoldKeepWorker`: the backup steps, the last-good marker syncs and the jobs that put a [hold's](backups.md#the-marker-a-hold-puts-on-its-backup) `.keep` on its backup, which must run where one backup directory is. Not in the list above: each node's backup heartbeat starts the queue of the directory it reads at runtime, concurrency 1, on that node only ([backups.md](backups.md#which-node-runs-a-step)) |
| `backups`    | `Backups.Worker`: only jobs enqueued before #2218, which it hands to `backup_steps`; still in 1.11, removed in a later release |
| `occurrence_backfill` | `Events.BackfillWorker`: the boot-time recompute of events' next dates, one job per recurrence engine version per day, ten minutes after boot ([events.md](events.md#recomputing-stored-dates-at-boot)) |
| `billing_sweeper` | The billing webhook sweeper's AshOban scheduler and worker jobs (`Billing.WebhookEvent`'s `redrive` and `give_up` triggers, every ten minutes): re-enqueue a provider event left with no job, or give up on it ([memberships.md](memberships.md#the-webhook-sweeper)) |
| `billing_maintenance` | Billing's scheduled upkeep (#3303, #3304): the daily purge of settled provider webhook events past retention ([memberships.md](memberships.md#retention-of-recorded-events)) and the hourly membership reconcile, which calls the payment provider for each stale membership ([memberships.md](memberships.md#reconciling-memberships-with-the-provider)). Apart from `billing_sweeper` so a slow provider never holds up the webhook sweeper |
| `backup_operations` | `Backups.Before.OperationWorker`: the editor operations that back up first, Empty trash and deleting a form that has submissions. Each job holds its slot while it waits for its backup, up to 2 hours (job timeout 150 minutes), so at most 3 run at once instance-wide and the request refuses a fourth ([backups.md](backups.md#backups-before-risky-operations-2228)) |
| `readback`   | `Readback.CheckWorker` (looks at a consumer's page after its webhook is acknowledged, paced per host; a look holds its slot for up to 30 seconds), `Readback.OpenWorker` (opens checks for a change made inside another transaction) and `Readback.SweepWorker` (every ten minutes, picks up checks whose webhook or job was lost). Apart from the sweep, idle until an admin approves a page address under **Webhooks → Page checks** |
| `scheduling` | Every-minute AshOban triggers (scheduled publish, scheduled unpublish/embargo) |
| `default`    | Daily AshOban triggers (trash purge, untitled sweep), and the boot-time and cron jobs that have no queue of their own, among them `Jobs.PrivateArgsScrub` (drops private args from finished jobs, ten minutes after boot and daily), `Backups.OperationHoldSweepWorker` (moves along backup holds, every 5 minutes), `Backups.OperationHoldKeepWorker` (removes an ended hold's `.keep`) and `Accounts.ErasureBackfill` |

The `scheduling` queue is isolated because its triggers run on a `* * * * *` cron: if they
share `default` with bulk publish/embedding work, the scheduler and worker jobs can sit queued
longer than their one-minute cadence, drifting scheduled publish/unpublish past their target
time.

The `newsletter` and `billing` queues are isolated for the same reason as `scheduling`, from
the other direction: a large newsletter blast must not starve transactional `mail`, and an
inbound payment webhook must not queue behind one — a delayed entitlement event is a paying
member locked out of what they just bought.

The `backup_steps`, `occurrence_backfill`, `billing_sweeper`, `billing_maintenance`,
`backup_operations`, `readback` and `media_maintenance` queues are isolated for the version they run under rather
than for load: during a rolling deploy, a node of the previous release still polls `default`, and would run a newer release's job with the older code, or
fail a job whose worker module it does not have. A deployment that builds Oban's `queues:`
list itself must carry all seven, or their jobs are queued and never run.

**Pool sizing.** Total worker concurrency above is 61, plus 1 for the backup directory queue
each node starts at runtime, all sharing the Ecto pool with web requests. Size `POOL_SIZE` (in `config/runtime.exs`) so jobs and web requests don't starve
each other:

```
POOL_SIZE ≈ (sum of Oban queue limits that do DB work) + (peak concurrent web DB checkouts)
```

A reasonable production starting point is **`POOL_SIZE=25`** for the default queue config on a
small node, then tune from the `kiln_cms.repo.query.queue_time` metric (rising queue time =
pool too small). Tune individual queue limits per deployment; cap the most bursty (`search`)
lower if embeddings dominate.

**Finished jobs stay for a week.** `Oban.Plugins.Pruner` deletes a finished job seven days
after it finished (`max_age: 60 * 60 * 24 * 7` in `config/config.exs`; there is no
environment variable for it). The week bounds how long job args, which can carry personal
data and sign-in links, sit in the database. It also means a burst of jobs stays in
`oban_jobs` for a week. The re-fire storms of releases before 1.15.0 (#3632) left one
install with a million-plus finished jobs and a 4.8 GB table. Since 1.15.0 the wave is bounded,
but upgrading does not shrink the table. To check it:

```sql
SELECT pg_size_pretty(pg_total_relation_size('oban_jobs'));
SELECT queue, state, count(*) FROM oban_jobs GROUP BY 1, 2 ORDER BY 3 DESC;
```

If finished `RefireWorker` jobs are most of it, you can delete them without waiting for the
Pruner. A finished re-fire is not among its worker's unique states, so its row deduplicates
nothing:

```sql
DELETE FROM oban_jobs
WHERE worker = 'KilnCMS.Firing.RefireWorker' AND state IN ('completed', 'cancelled', 'discarded');
```

A `DELETE` frees the space for Postgres to reuse but does not return it to the disk. Plain
`VACUUM oban_jobs` runs alongside the queues. `VACUUM FULL oban_jobs` returns the space, but
holds an exclusive lock on the table while it rewrites it: no job is picked up or finished
until it is done, and a backup's `pg_dump` waits on it too
([backups.md](backups.md#when-pg_dump-waits-for-a-table-lock-2844)). Run it in a quiet
window.

**Change-feed streams.** Each open `GET /api/feed` stream holds one request
process on its node for as long as the client stays connected, but no database
connection while it waits for events. A resume replays from the database, and
at most 8 resumes replay at once per node. Streams are capped per API key or client
address (50) and per node (20,000), and they are left out of the Phoenix
request-duration metrics, which they would swamp; watch
`[:kiln_cms, :delivery, :feed, :sse, …]` instead. The limits and the proxy
settings are in [api.md → Change feed (SSE)](api.md#change-feed-sse).

A publish hands its event to the site's relay (`KilnCMS.Delivery.Feed.Relay`),
which sends it to the node's subscribers **at most 1,000 at a time, with a
1 ms pause between chunks** (#2083), so a site with many open streams doesn't
make every one of them runnable at once and hold up the publisher. A topic
with up to 1,000 subscribers gets the event in one go, as before. With 10,000,
the last subscriber hears it about nine pauses (10–20 ms) later, and the other
sites that share the relay's partition wait for that fan-out. To tune it:

```elixir
config :kiln_cms, KilnCMS.Delivery.Feed.Relay, chunk_size: 1_000, pause_ms: 1
```

The measurements are in [Benchmarks](benchmarks.md#with-a-paced-relay).

## Search and the pool

A search is the heaviest anonymous read Kiln serves: `KilnCMS.Search.global/2` runs a
section per content type, taxonomy resource and (outside `/api/search`) media, and each
content section fuses up to nine legs. Since #1712 it is built to share the pool:

- **At most two sections in flight.** `section_concurrency` (`config :kiln_cms,
  KilnCMS.Search`) caps how many sections run at once, and so how many connections one
  search can hold. It defaults to **2**. It was 4, which filled the default 10-connection
  pool at two and a half concurrent searches. At 1 a lone search takes about twice as long,
  so 2 is the default. Raise it only on a pool sized for `section_concurrency × concurrent
  searches` on top of Oban and every other request. See
  [Size the section concurrency for a site with many sections](#size-the-section-concurrency-for-a-site-with-many-sections).
- **A connection per query, not per search.** Each query checks a connection out and gives
  it back. Holding one checkout for a whole search was tried and made things worse. The
  connection sat idle between queries, and a cache fallback inside the search, which then
  ran in Cachex's own process, needed a second one. At ten clients the pool dropped nearly
  every request. (Since #2823 a cache miss from a process that holds a connection runs on
  that connection, uncached; the idle connection is still reason enough.)
- **`503`, not `500`, when the pool gives up.** A checkout the pool drops
  (`connection not available and request was dropped from queue`) makes `GET /api/search`
  answer `503 temporarily_unavailable` with `Retry-After: 1`, which is never cached.
- **Legs read ids.** Fusion needs only ids. The records are read once, for the hits kept,
  and `/api/search` reads only the fields it renders, so a search no longer decodes block
  trees it throws away.
- **The title leg is indexed.** `<table>_title_lexemes_index` is a GIN index on each
  title's lexemes. A rare-word title lookup on 1,700 posts went from a 7.4 ms sequential
  scan to 0.04 ms.
- **The compound and alias legs check names cheaply first** (#3760). The compound leg
  matches a query that writes a name spaced or joined differently (`huangqi` for Huang
  Qi); the alias leg matches a query that contains a record's flagged name. Testing a
  row's names unpacks its `custom_fields`, so both put a check on the row's stored name
  lexemes in front of it:
  - **The check runs first.** With two or more flagged fields, the SQL used to put it
    after the `EXISTS`, so it spared nothing: on one production install with three
    flagged fields, every row ran all three, about 0.5 s for one compound read over 2,000
    herbs that matched nothing. It now comes first.
  - **A row's flagged fields are read together.** The rows that pass used to have
    `custom_fields` read again for each flagged field. A large map is stored out of line,
    so each read fetched and decompressed all of it. One `EXISTS` now covers every flagged
    field. On 2,060 synthetic records with three flagged fields, about 47 KB of
    `custom_fields` each and nearly every row passing the check, an alias read went from
    33–77 ms to 28–59 ms. With maps of about 150 bytes there is nothing to save, and the
    same alias reads take 1–3 ms longer (7–20 ms to 8–23 ms).
  - **The compound check is stricter.** It used to pass a row holding any one lexeme of
    any rewrite, which on a catalog of short pinyin syllables is most rows. Now a row
    passes only if it holds every lexeme of at least one rewrite, and the title half
    rechecks the title the same way. The check is built once per query, not per row. A
    rewrite of one lexeme (`huang qi` joined to `huangqi`) filters as before.
  - **Fewer queries reach it.** A query word is split into a name only when one name (a
    title, one flagged value, or one item of a flagged list) holds the parts as adjacent
    words, in order. Before, every part being a word of some name was enough, and on a
    catalog of pinyin names that cut ordinary words into syllables: `huang` into
    `hua ng`, `pain` into `pa in`. So the compound leg ran, and matched nothing, on
    queries such as `huang qi` or `lower back pain with cold`. Now neither query is
    rewritten. The site's name dictionary holds each name's runs of two and three words
    to check this: on 2,000 records with a title and three flagged fields, about 775 KB
    instead of 124 KB, built in about 26 ms and cached per site for 5 minutes.
- **The term-evidence gate is timed on its own** (#3760). When the gate is on and the keyword leg finds
  nothing, the fuzzy step first asks the gate whether the query is junk or a typo. Its
  time is the `gate` entry in `Server-Timing`, and `fuzzy` is the trigram reads alone, so
  a slow `fuzzy` and a slow gate no longer look the same
  ([api.md](api.md#search-budget-and-server-timing)).
  A search over several content types splits the query into the gate's terms when the
  first type needs them, and the other types reuse them instead of asking again.
- **Analytics off the request.** The `search_queries` upsert runs on the task supervisor.
- **A budget per search** (#2166). `query_budget` (`config :kiln_cms, KilnCMS.Search`,
  milliseconds, default **1500**, `:infinity` for none) caps how long one sweep may take.
  The query embedding gets half of it. A leg still running at the deadline is dropped
  unless it finishes within `cut_grace` (below), the legs that finished are fused, and
  a reranker that misses it leaves fused order.
  `GET /api/search` then answers `partial: true` with the cut legs under `incomplete`,
  and sends `cache-control: no-store` so no shared cache keeps the cut answer. A normal
  search takes tens of milliseconds, so the budget only bounds the tail: a cold serving,
  a slow nearest-neighbour scan, a pool queue during a deploy. Every response carries a
  `Server-Timing` header with the time per leg, so the slow part shows in the browser's
  network panel or a `curl -D -`.
- **A limit on query embeddings in flight.** `embed_slots` (`config :kiln_cms,
  KilnCMS.Search`, default `batch_size` and at least **4**) is how many budgeted query
  embeddings may be in the serving at once on a node. A search past it skips its
  `semantic`, `block` and `tag` legs and answers `partial`, instead of queueing behind
  embeddings a budget has given up on. It is separate from `batch_size`, the serving's
  compiled shape: with `batch_size: 1`, the right shape for one query at a time,
  overlapping searches still each need an embedding, and run them one after another.
  An `incomplete` that lists exactly those three legs with `embed;dur=0` in
  `Server-Timing` means the slots were full, not that the search was slow.
- **A grace before the budget kills a section** (#2614). With `section_concurrency`
  above 1 (the default is 2) each content section runs in its own task, and a section
  checks the deadline only between its legs. A task still running at the deadline used
  to be killed at once. Killing one mid-query costs its database connection: Postgrex
  sends Postgres a cancel request, so the query does not keep running there, but
  DBConnection drops the connection and opens a new one, which against a remote
  database is a TLS handshake and authentication. Now the sections still running at
  the deadline get `cut_grace` (`config :kiln_cms, KilnCMS.Search`, milliseconds,
  default **100**) to return on their own; a section that does is kept, with its
  finished legs, and only the ones still running after the grace are killed. The cost is the tail: a cut search may answer up to `cut_grace`
  after `query_budget`. The grace saves only the connections whose query ends inside
  it. A longer query is still killed, and a section that was waiting for a connection
  at the deadline may get one during the grace and start its query. Set `cut_grace: 0`
  for the old behavior. At `section_concurrency: 1` nothing is killed and the setting
  does nothing. `kiln_cms_search_budget_cut_returned` and
  `kiln_cms_search_budget_cut_killed` show how often each happens
  ([observability.md](observability.md#search-budget-cuts)). Why a grace and not a
  per-query `statement_timeout`, with the measurements:
  [ADR 0104](decisions/0104-a-search-the-budget-cuts-gets-a-grace-window-then-a-kill-not-a-server-side-statement-timeout.md).

Measured with `scripts/benchmarks/api_latency.sh` (#1546): `MIX_ENV=prod`, `POOL_SIZE=10`,
500 pages, 1,500 posts and 200 drafts, closed-loop clients, Apple M5 Pro with PostgreSQL
on the same host. The laptop was shared with other work: load average 10–25 before and
6–12 after. Server-side p50 / p95 / p99 in ms, for the warm pass (the cold pass reads
the same):

| Query | Clients | Before | After | Throughput before → after |
|---|---|---|---|---|
| rare word | 1 | 36.0 / 52.3 / 65.4 | 23.4 / 25.8 / 27.9 | 26 → 43 req/s |
| rare word | 10 | 69.2 / 110.0 / 125.8 | 50.4 / 93.5 / 108.0 | 141 → 186 req/s |
| rare word | 50 | 351.3 / 437.8 / 550.1 | 246.8 / 314.0 / 359.2 | 144 → 206 req/s |
| common word | 1 | 48.2 / 66.9 / 75.8 | 29.2 / 36.3 / 38.5 | 20 → 33 req/s |
| common word | 10 | 280.0 / 486.3 / 571.3 | 94.6 / 140.7 / 152.1 | 34 → 102 req/s |
| common word | 50 | 1,254 / 2,161 / 3,334 | 481.6 / 574.0 / 624.9 | 36 → 106 req/s |

A single search now meets the 50 ms target. Beyond ten clients, latency is bounded by
throughput rather than by the pool: with 50 closed-loop clients at 206 req/s, each request
waits about 240 ms by Little's law. What is left per request is CPU, the Ash
query-building for about thirteen reads, and, for a word on every document, ranking every
match before the top-N sort (#1712, cause 3).

### Turn off JIT for search-heavy sites

Postgres compiles a statement to machine code (JIT) when the planner's cost estimate
passes `jit_above_cost` (100,000 by default). The compound and alias reads on a large
content type can be estimated far above that, because the planner cannot tell how few
rows the name check lets through, even when they return nothing. On one install (#3760)
JIT added 60 to 100 ms to each such statement, on top of its execution time, in every
section where it ran. If `Server-Timing` shows the `alias` or `compound` legs costing tens
of milliseconds per section, check a plan with `EXPLAIN (ANALYZE)`: a `JIT:` block with a
`Total` near the execution time means the compile is the cost. Turn it off for the
database Kiln uses (the database named in `DATABASE_URL`):

```sql
ALTER DATABASE your_kiln_database SET jit = off;
```

New connections pick it up; restart Kiln, or wait for the pool to recycle its
connections. Kiln's own queries are short OLTP reads and writes that gain nothing from
JIT. Turning it off globally (`jit = off` in `postgresql.conf`) is also fine if the
server runs nothing that does.

### Size the section concurrency for a site with many sections

Each leg is its own query, and every query pays a fixed cost before it does any work:
building the Ash query, the policy check, a connection checkout and the round trip to
Postgres. The benchmark above has its content in two types. With many types, that floor adds up. One
production install (#3760) sweeps 22 sections; there the indexed title leg, which takes
0.04 ms in Postgres, took 4 to 5 ms per section, and each leg pays a similar floor. A content
section runs up to nine legs, so the floor alone is about:

```
floor ≈ sections × legs per section × per-query floor ÷ section_concurrency
```

At 22 sections, nine legs, 5 ms and the default of 2, that is about half a second before
any leg does real work. On such a site, a search that takes far longer than the "tens of
milliseconds" above is mostly floor, and `Server-Timing` shows it as every leg costing
roughly the same small amount per section.

The default stays at 2, because it is the one that is safe on the default 10-connection
pool. A larger pool can take more:

1. Add up what the pool already has to serve at peak: the Oban queues that do database
   work and the other web requests (the formula in Oban queues and pool sizing, above).
2. Take the connections left over and divide them by the searches you expect at once. That
   is the most `section_concurrency` can be before searches queue for connections or make
   other requests queue.
3. Set it in your overlay's config. There is no environment variable for it:

   ```elixir
   config :kiln_cms, KilnCMS.Search, section_concurrency: 4
   ```

4. Watch `kiln_cms.repo.query.queue_time` after the change. If it rises, the pool is
   now too small for what runs on it: lower `section_concurrency` again or raise
   `POOL_SIZE`.

More concurrency divides the floor; it does not remove it. Going from 2 to 4 roughly halves
the floor's share of a lone search and doubles the connections each search can hold.

## Telemetry to watch

These are defined in `KilnCMSWeb.Telemetry.metrics/0`. Two things can read them:

- **LiveDashboard → Metrics**, at `/dev/dashboard` in development.
- **The Prometheus exporter**, in production, but **only when `KILN_METRICS_ENABLED` is on**.
  It is off by default, and a stock install records none of them. For the listener, its
  exposure and the scrape config, see
  [`observability.md`](observability.md#prometheus-and-grafana).

Durations are histograms in milliseconds, so a p95 is
`histogram_quantile(0.95, sum by (le, route) (rate(<name>_bucket[5m])))`.

- `phoenix.router_dispatch.stop.duration` (tag `route`) — **per-route latency**. The
  headless-API row above is this metric with `route="/api/content/:type/:slug"`.

- `kiln_cms.cache.content.count` (tag `result: hit | miss | coalesced | error`) — **cache hit
  rate**
- `kiln_cms.cache.fill_discarded.count` (tags `cache`, `reason`) — cache fills served but not
  stored because a save cleared the key while they ran; with `cache="kiln_cms_content_cache"`
  it follows the write rate. `kiln_cms.cache.bust_unmarked.count` should stay at zero
  ([observability.md](observability.md#cache-fills-discarded-after-a-bust))
- `kiln_cms.delivery.render.duration` (tags `type`, `status`) — delivery latency
- `kiln_cms.firing.fire.duration` (tags `type`, `mode`) — publish/firing cost
- `kiln_cms.repo.query.queue_time` — DB pool pressure (pool-size signal)
- `oban.job.stop.duration` / `oban.job.exception.count` (tags `queue`, `worker`) — queue
  throughput, latency, and failures (alert on queue backlog)
- `kiln_cms.search.budget.cut.returned` / `kiln_cms.search.budget.cut.killed` — search
  sections that stopped on their own inside `cut_grace` after the query budget's
  deadline, and those killed after it; a steady `killed` rate means reconnects
  ([Search and the pool](#search-and-the-pool))

## Running a basic load check

The delivery hit path is the one to baseline. With the app running (`mix phx.server`) and a
published page at `/<slug>`:

```bash
# Cache-hit HTML delivery (warm the cache with one request first).
curl -s -o /dev/null http://localhost:4000/<slug>
hey -z 30s -c 50 http://localhost:4000/<slug>          # or: oha / wrk / k6

# Headless artifact (JSON surface).
hey -z 30s -c 50 http://localhost:4000/api/content/page/<slug>
```

k6 sketch for the two surfaces:

```js
import http from "k6/http";
import { check } from "k6";

export const options = { vus: 50, duration: "30s" };

export default function () {
  const html = http.get(`${__ENV.BASE}/${__ENV.SLUG}`);
  check(html, { "html 200": (r) => r.status === 200 });

  const api = http.get(`${__ENV.BASE}/api/content/page/${__ENV.SLUG}`);
  check(api, { "api ok/503": (r) => r.status === 200 || r.status === 503 });
}
// BASE=http://localhost:4000 SLUG=my-page k6 run delivery.js
```

Watch `kiln_cms.cache.content.count` (should be almost all `hit`), the route p95 against
the table above, and `repo.query.queue_time` for pool pressure. For the editor
autosave / publish SLOs, the matching `kiln_cms.editor.*` metrics exist
(`KilnCMSWeb.EditorTelemetry`). They are recorded only when the exporter is on, like
everything else.

Two things make a single-machine load test measure the wrong thing:

- **The per-IP rate limits.** `KilnCMSWeb.RateLimit` allows `api` 120 requests a minute
  and `delivery` 300 a minute from one address. From a single client, anything past the
  first second is a `429`. Check the status counts: if `ab` reports `Non-2xx responses`,
  the run measured the limiter, not delivery. For a benchmark run, raise the limits on
  the node under test:
  `Application.put_env(:kiln_cms, KilnCMSWeb.RateLimit, limits: %{api: {100_000_000, 60_000}, delivery: {100_000_000, 60_000}})`.
  Every client class inside `:delivery` is a percentage of that limit
  ([bot-budgets.md](bot-budgets.md)), so raising it raises them all. Two things to
  know: `curl` counts as another bot (150 a minute at the shipped limit, half a
  browser's), while `hey`, `oha`, `k6` and `ab` count as browsers; and this
  `put_env` replaces the whole `KilnCMSWeb.RateLimit` config, which drops the
  `delivery_classes` key the `KILN_BOT_BUDGET_*_PERCENT` variables write, so the
  built-in class defaults apply on that node until it restarts.
- **The `Host` header.** Send the canonical `PHX_HOST`. A host that names no org (such as
  `127.0.0.1` when `PHX_HOST=localhost`) falls back to the default org through a database
  read on every request. Under load that read queues on the pool behind the view-tracking
  writes and adds 10–20 ms at p95. Real traffic doesn't pay that, so the run would
  overstate latency.

To read p95 off the exporter rather than the load tool, scrape `/metrics` before and after
the run and apply `histogram_quantile` to the difference in bucket counts. Sub-millisecond
values all fall in the first bucket (`le="1.0"`), so the histograms can't resolve below
1 ms.

## Baseline

The first recorded baseline, taken on 2026-09-19 against `main` after v0.9.0, plus the exporter (#1362).
**It comes from a laptop, not a server.** Treat it as an order of magnitude, and as proof
that the measuring path works. It is not a capacity figure.

- **Host:** Apple M5 Pro, 18 cores, 24 GB. The machine was shared with other workloads
  during the run (load average 27–52), which is why the ranges are wide.
- **Stack:** Erlang/OTP 29 with Elixir 1.20, PostgreSQL 17 on the same
  host, `MIX_ENV=prod mix phx.server`, default `POOL_SIZE` (10), logging at `:info`.
- **Data:** one published page with its artifacts fired, so every request is a cache hit.
- **Load:** `ab -k -c 20 -n 30000 -H "Host: localhost"`, after a 3,000-request warm-up.
  Rate limits were raised as described above.
- **How p95 was read:** from `phoenix_router_dispatch_stop_duration` on the exporter,
  using the difference between scrapes. It is origin-side and excludes the client and the
  network.

| Route | Runs | Throughput (req/s) | Server-side p50 | Server-side p95 | Server-side p99 |
|---|---|---|---|---|---|
| `GET /api/content/page/welcome` (fired JSON artifact) | 4 | 6,400–15,300 | 0.6–1.6 ms | **2.7–7.4 ms** | 5.7–16.7 ms |
| `GET /welcome` (HTML, cache hit) | 4 | 3,600–18,000 | 0.8–3.1 ms | **1.7–10.4 ms** | 2.6–23.3 ms |

Both are well inside the 50 ms targets. `GET /api/locales`, which does no database work
and no view tracking, reached 16,000 req/s at a p95 of 1.9 ms, which is roughly the cost of
the endpoint and the `:api` pipeline alone.

The spread tracks the other load on the machine more than anything Kiln did. The delivery
routes also pay for their own side effect: each view writes two upserts from a supervised
task (`KilnCMSWeb.ViewTracking`), and with every request on one document those upserts
contend for the same rows. `repo.query.queue_time` p95 reached 56 ms (API) and 232 ms (HTML) in the runs where it was recorded,
without reaching request latency. The writes are asynchronous, and the task supervisor
sheds them at `max_children`. Under a real spread of documents the contention is lower.

The headless API across a realistic corpus (JSON:API, GraphQL, search, sync;
cold and warm; 1–50 concurrent clients) was measured for #1546 on 2026-09-27:
see [`benchmarks.md`](benchmarks.md), and `scripts/benchmarks/` to rerun it.
Still to measure: the cache-miss HTML path, editor autosave and publish, and
all of it on production-shaped hardware.
