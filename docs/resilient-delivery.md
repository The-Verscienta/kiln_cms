# "Stays up when the database doesn't" delivery

A reliability guarantee competitors structurally can't match: **public delivery
keeps answering through a full Postgres outage**, for any content whose fired
artifact is warm in cache
([#341](https://github.com/The-Verscienta/kiln_cms/issues/341); see also #353
static/edge export, which snapshots the same immutable artifacts).

## The asymmetry

Kiln's delivery reads **immutable, pre-fired artifacts** from in-BEAM caches, not
the live block tree. A request-per-query CMS (Node/PHP) must reach the database
on every request; Kiln doesn't have to. The BEAM keeps the cache and the web
layer running independently of the database connection, so a DB outage degrades
gracefully instead of taking the site down.

## The guarantee (and its edge)

For a given piece of content, delivery answers with **zero database access** when
both of these are warm in the in-BEAM cache:

1. the **slug → record** resolution (`KilnCMS.Cache`, invalidated precisely on
   content writes), and
2. the **fired artifact body** (`KilnCMS.Firing.Cache`, populated on firing).

Under those conditions a full Postgres outage is invisible to the reader. Content
that is *not* warm during an outage returns a retryable **503
`temporarily_unavailable`** instead of crashing the request — an honest "try
again shortly," not a 500.

Point-in-time delivery (`?as_of=`, #338) reconstructs from PaperTrail history and
therefore *does* need the database; it is not covered by this guarantee.

## How it works

`KilnCMS.Firing.Delivery` is the resilient read path used by
`KilnCMSWeb.ArtifactController`:

- **Resolution is cache-first** through `KilnCMS.Cache.fetch_published/5` — the
  headless artifact API previously resolved the slug straight from Postgres on
  every request, so even a fully-warmed artifact couldn't be served with the DB
  down. Routing it through the (already-invalidated) content cache closes that
  gap.
- **The body read is cache-first** (`KilnCMS.Firing.Cache` → artifact table).
- **Every database touch is wrapped.** A DB failure is classified
  (`db_unavailable?/1` — a raw `DBConnection`/`Postgrex` error, or Ash's wrapped
  form) and turned into `:unavailable`; a genuine bug is never swallowed
  (re-raised). A warm request never reaches this wrapping because it never
  reaches the database.

## Verification

The guarantee is tested by dispatching real delivery requests from a **bare
spawned process** that, in the async test sandbox, has no database allowance — so
any query raises exactly as an outage would:

- `KilnCMSWeb.ArtifactControllerResilienceTest` — warm content (all surfaces) is
  served `200` through the simulated outage; cold content degrades to `503`.
- `KilnCMS.Firing.DeliveryTest` — cache-hit resolution/body reads return without
  touching the DB; cold reads return `:unavailable`; error classification.

## Operating notes

- The guarantee depends on `KilnCMS.Cache` being enabled (the default). Disabling
  it (`config :kiln_cms, KilnCMS.Cache, enabled: false`) removes the resolution
  cache and hence the resolution-side resilience.
- Warming: content is warm after it's been fired (body) and requested once
  (resolution). A cache eviction (TTL, LRW cap, or an invalidating write) means
  the next request re-warms from the DB — so the guarantee covers a *hot* working
  set, which is exactly the traffic that matters during an incident.
- On a multi-node deployment, a fire leaves its document warm only on the node
  that ran it. Since 1.15.0 every other node drops its copy of the body
  (an unpublish or purge drops it everywhere) and reads it from the database
  on its next request, so no node serves the old body until the TTL
  ([#3433](https://github.com/The-Verscienta/kiln_cms/issues/3433)). A document
  re-fired just before an outage is therefore cold on those nodes and answers
  `503` there until the database is back. Since 1.15.0 a change to what is
  published (unpublish, trash, expiry, or an audience change on a live page)
  also drops the page's cached HTML on every node, so an unpublished or newly
  gated page is served from the database, or not at all, on every node's next
  request.
- The request guards in front of delivery do not take it down with the
  database:
  - **Blocked addresses** ([ip-blocking.md](ip-blocking.md)) keep a site's
    rules in a cache for one minute. Once that runs out during an outage,
    each request tries to read the rules, fails, logs
    `IpBlocklist: could not read the block rules; failing open` and is let
    through. A failed read is not cached, so every dynamic request makes that
    one attempt until the database is back: the warm path is no longer free
    of database access after the first minute, though it still answers.
  - **The `:delivery` rate limit** counts in each node's memory (ETS), not in
    Postgres. **Bot budgets** ([bot-budgets.md](bot-budgets.md)) fall back to
    the operator's ceilings when a site's own values can't be read, and
    remember that answer for 20 seconds; browsers never read them.
  - **Smart 404 blocking** counts off the request path and fails open: the
    404 renders and nothing is blocked. **Crawler verification** asks DNS.
    The one database question it asks during a request is when the 404
    guard first saw a DuckDuckBot address outside DuckDuckGo's list
    (`crawler_sightings`, #2852), and only while the guard is on. With the
    database down, the node's cached copy of that sighting decides, or, with
    none, the claim is not counted. The node logs
    `Crawler sighting store unavailable (…)` at most once a minute and does
    not ask again about that client for 30 seconds.
- A shared multi-node cache (Redis/Dragonfly) behind the existing tier-2 seam
  would extend warmth across a rolling restart; deferred until measured (D2).
