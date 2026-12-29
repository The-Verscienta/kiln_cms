# v1.0 success metrics

The [project plan](../KilnCMS_Project_Plan.md) set five success metrics for
v1.0. This page records what each one measured, when, and how, including the
ones that were missed (#1546). A missed metric is information for the 1.0
decision, not an automatic blocker: the maintainer decides.

| Metric | Result (at 1.0.0, 2026-10-02) |
|---|---|
| [An editor builds a page in under 5 minutes](#editor-page-building-and-beta-feedback) | **Met.** Beta round 2 on `v1.0.0-rc.2`: all 10 testers finished Scenario A in under 5 minutes, average 3:33, with 5 non-technical authors (testers 6–10) |
| [Positive beta feedback](#editor-page-building-and-beta-feedback) | **Met.** Round 2 rated it mostly B+ (about 8/10) and met the v1 bar; the same testers found no issues on `v1.0.0-rc.3` |
| [Test coverage over 80%](#test-coverage-over-80) | **Met.** 87.7% on `main` at `v1.0.0-rc.3`, against a CI floor of 85.8 |
| [Headless API p95 under 50 ms](#headless-api-p95-under-50-ms) | **Partly met** (measured 2026-09-27). Delivery, JSON:API and GraphQL reads: p95 under 43 ms with 50 concurrent clients. Search, re-measured 2026-10-02 after #1725: 14–19 ms alone and 18–60 ms with 10 clients (a common word misses, a rare one meets), 197–231 ms with 50 ([search, after #1725](#search-after-1725)). The sync API initial page, which missed from 10, is under 15 ms p95 from 10 since #1713 (re-measured 2026-10-02) |
| [Zero-downtime releases](#zero-downtime-releases) | **Not shown.** Migrations are now held to expand/contract in CI (#1716), but no swap has been run under traffic. The maintainer accepted shipping 1.0 without it (decision 2026-10-02) |

## Next measurements

**Status: proposed protocol.** Keep the historical baselines below intact.
Report the Kiln tag, time window, denominator, failures and exclusions for
each new observation. Do not substitute a target for a measurement.

| Question | What to report |
|---|---|
| Has a correction reached a site? | From the same transition, report endpoint acknowledgement and first verified downstream revision separately. Give the probe interval, p50/p95 for observed successes and counts of stale, unreachable and unsupported targets. |
| Can teams adopt independently? | Report [pilot cohorts](adoption-strategy.md), time to first approved publication, support hours and retention. Separate measured trials from walkthrough estimates. |
| Can operators upgrade reliably? | For each version pair record dataset size, migration time, downtime, manual changes and recovery outcome. Report cumulative effort over six months per [release plan](release-lifecycle.md). |

## Provenance: share of published artifacts signed

The 1.7 measure (#1929) is the share of published artifacts carrying a
manifest that this instance can verify.

**First reading: pending.** It is taken on kilncms.dev after the 1.7 deploy
and its re-fire sweep, then recorded here. Until then the expectation is
structural: an install that has a key and has re-fired is at 100%, because
every fire signs, and an install with no key is at 0% and shows a banner.

### How it is measured

`KilnCMS.Provenance.coverage/2` counts `published_artifacts` rows on the
`json` surface (one per published document): every row, the rows with a
stored manifest, and the rows whose manifest names a key the instance can
resolve (active or registered retired). The share is the last over the first.

```bash
mix kiln.provenance.coverage
/app/bin/kiln_cms rpc "IO.inspect(KilnCMS.Provenance.coverage(nil, key_ids: :manifest))"
```

These numbers are emitted every five minutes as
`kiln_cms.provenance.coverage.{share,verifiable,both_signed,total}` telemetry.
`both_signed` is how many manifests have an RSA and an ML-DSA-65 signature
([provenance.md](provenance.md#how-much-is-signed)).

## Live delivery: unpublish to last endpoint

The 1.5 baseline measures **unpublish to last webhook acknowledgement,
p95**. [Read-back checks](webhooks.md#check-that-the-page-really-changed)
measure when Kiln first observes the change on an approved page.

| Measurement | Site and endpoints | Window | Withdrawals measured | p50 | p95 | Lost | Measured on |
|---|---|---|---|---|---|---|---|
| Unpublish to last webhook endpoint | Verscienta.com staging, its production endpoint set: 1 endpoint (`verscienta.com/webhooks/kiln`, self-hosted) | 24 h to 2026-10-26 01:32 UTC | 56 | 0.14 s | 0.58 s | 0 | 2026-10-26, Kiln 1.5.1 |

**About this row.** The site has a single webhook endpoint, on its own server,
so this is the time to that one receiver rather than the slowest of several.
All 56 withdrawals in the window reached it: none was lost, sent to no
endpoint, or still open when it was read. The slowest took 0.71 s. An earlier
read of six withdrawals, on 2026-10-25, gave p50 0.17 s and p95 0.48 s.

### What is measured

Every publish and withdrawal opens one propagation record (#1927,
`KilnCMS.Propagation`):

- **Start:** the transition's dispatch, just after its write commits.
- **Endpoints:** each webhook delivery of the transition points back at the
  record. A delivery is terminal once it gets a 2xx (`delivered_at`) or is
  given up on.
- **CDN:** when `KILN_CDN_PURGE_URL` is set, the record also waits for the
  purge covering it to be acknowledged or to fail.

The record settles once all of that is terminal. Then:

- **Endpoint latency:** from the transition to the **last** endpoint's 2xx.
  A transition where any endpoint was given up on has no latency and counts as
  *lost*; for a withdrawal it is also on the document's governance trail as
  "Retraction not delivered". A transition sent to no endpoint has no latency
  either.
- **CDN latency:** recorded beside it, but not part of this number.
- **Percentiles:** nearest-rank over the settled transitions in the window
  that reached every endpoint.
- **Withdrawal:** an `unpublished`, or the trashing of a live document.
  Archiving a live document counts once, through its `unpublished`.

What this does **not** measure:

- **Endpoint processing:** a webhook is delivered when the endpoint answers
  2xx, not when the consumer has finished acting on it. A consumer that
  accepts the request and then rebuilds asynchronously adds its own time on
  top. [Read-back checks](webhooks.md#check-that-the-page-really-changed)
  look at the page itself, on a site that approved its address. Their numbers
  are separate, and none has been published here.
- **Open pages:** the later SSE measurement ends at event parsing. When a
  browser renders the change remains a separate question.

### How to take it

On the site being measured, with its real endpoint set subscribed:

1. Run a batch of withdrawals: unpublish published documents, spread out over
   the window so they don't share a CDN purge or a busy endpoint.
2. Read the result:

   ```bash
   mix kiln.propagation --kind withdraw --days 1
   ```

   It prints `withdraw  n=…  p50=…  p95=…  max=…  lost=…  no-endpoints=…  open=…`,
   which is this number. A second line that starts `withdraw  read-back` appears
   when the site had read-back checks in the window; don't mix the two.
   In a release, call `KilnCMS.Propagation.percentiles/2` from a remote
   console (`bin/kiln_cms remote`).
3. Record the row above:
   - the window and `n`;
   - `lost`: a lost withdrawal is a failed measurement, not a slow one;
   - the date, the Kiln version, and the endpoint set (count and receiver
     hosting).

Ongoing, an operator graphs the `[:kiln_cms, :propagation, :complete]`
telemetry event. `KilnCMSWeb.Telemetry` reports it as
`kiln_cms.propagation.complete.endpoint_latency_ms`, tagged by `kind`.
Propagation records are kept for 90 days
(`config :kiln_cms, :propagation, retention_days:`).

## Live blog: an update every few seconds

A live blog publishes many small records related to one parent, one every few
seconds (#2049, U6 in the
[verscienta-news plan](https://github.com/The-Verscienta/kiln_cms/blob/main/docs/plans/2026-10-19-verscienta-news.md)). This measures
what that write pattern costs: each update's fire and feed event, whether the
parent re-fires, the Oban queues, the database, and the change feed (#2050)
with 0, 1,000 and 10,000 subscribers.

Measured on 2026-10-24 against `main` at `c4946b059` (the feed's server side,
2.1, merged), with
[`scripts/benchmarks/live_blog.sh`](https://github.com/The-Verscienta/kiln_cms/blob/main/scripts/benchmarks/README.md#live-blog-firing-benchmark).

**In short:**

- **The parent does not re-fire.** Across 1,502 updates the story fired 0
  times, and nothing else did either. Each update cost exactly one fire and
  one feed event. An update references its story, so the edge points
  update → story, and publishing an update re-fires nobody.
- **Firing keeps up.** Publish start to fired artifact p95 was 60–63 ms
  with up to 1,000 feed subscribers. The firing queue never held more than
  one job.
- **10,000 feed subscribers slow the publish itself**: publish p95
  went from 36 ms to 357 ms, and p99 from 81 ms to 1.5 s. The feed broadcast
  from the publisher's own process, so the editor's request paid for the
  fan-out. #2083 moved the local fan-out to a relay: p99 is now 143 ms, but
  p95 was still about four times the 0-subscriber leg (see
  [With the feed relay](#with-the-feed-relay)). The relay now paces its
  sends, and 10,000-subscriber publish p95 is within noise of the
  0-subscriber leg ([With a paced relay](#with-a-paced-relay)).
- **The fan-out goes the other way.** One live edit of the story re-fires
  every update that references it: 486–513 re-fires, drained in 1.4–1.7 s,
  at about 30 queries and 20 commits each. Its single feed event lists all
  of them in `affected`. That is bounded, not a storm (`RefireWorker`
  dedupes pending jobs per document). It would become one if the story were
  edited with every update, so the live-blog design must not do that (see
  below).

### How it was measured

| | |
|---|---|
| Machine | Apple M5 Pro, 18 cores, 24 GB, macOS; Kiln and PostgreSQL 17 on the same machine |
| Other load | Shared with other work. Load average 4–19 at the start of a leg (in the table) |
| Build | `MIX_ENV=prod`, Erlang/OTP 29, Elixir 1.20.4, `POOL_SIZE=10`, `firing` queue 5 wide (the production defaults), lean build (no ML) |
| Database | Its own, created for the run and dropped after it. The same corpus as the API benchmark: 500 pages, 1,500 posts, 200 drafts, 8,000 fired artifacts |
| Model | The story is a published page in a "Live" category (the section front). Each update is a published post in that category with a `:reference` field to the story, which has an inverse, so the story's reverse field lists its updates. The overlay's `LiveStory`/`LiveUpdate` types fire through the same engine and the same reference edges |
| Load | One update every 2–5 s (uniform) for 30 minutes per leg, each created and published through the domain actions as an admin. A fresh story per leg |
| Subscribers | N processes in the same BEAM on the site's feed topic. This run excludes the SSE transport measured separately below |

### Results

Milliseconds. "Fire" runs from publish start to the update's `{:fired, …}`
broadcast, which is sent once its artifacts are persisted. "Feed event" runs
from publish start to the feed's `published` event (its telemetry, which
fires once the broadcast had been sent, before #2083). "Last subscriber" is when the last
of the N subscribers received that event. Query and commit figures are per
update, net of an idle baseline taken over 300 s after the legs (13.1
queries/s, 9.7 commits/s).

| Feed subscribers | Updates | Publish p95 | Fire p50 | Fire p95 | Fire p99 | Feed event p95 | Last subscriber p95 | Story re-fires | Other fires | Load average |
|---|---|---|---|---|---|---|---|---|---|---|
| 0 | 513 | 35.9 | 36.2 | 59.5 | 136.5 | 52.6 | – | 0 | 0 | 18.8 |
| 1,000 | 503 | 41.5 | 49.2 | 62.7 | 128.8 | 54.4 | 57.6 | 0 | 0 | 4.3 |
| 10,000 | 486 | 356.8 | 128.6 | 376.7 | 1,493.1 | 398.3 | 405.6 | 0 | 0 | 7.2 |

| Feed subscribers | Firing queue depth p99 / max | All queues p99 / max | Queries / update | Query ms / update | Commits / update |
|---|---|---|---|---|---|
| 0 | 0 / 1 | 5 / 223 | 142 | 37 | 84 |
| 1,000 | 0 / 1 | 0 / 2 | 111 | 32 | 60 |
| 10,000 | 1 / 1 | 2 / 266 | 124 | 197 | 70 |

Queue depth is `available` + `executing` jobs, sampled every second. The
two spikes in the "all queues" column are a periodic job in another queue;
`firing`, `search` and `webhooks` never went past 1. Query time is the Repo's
`total_time`, which includes waiting for a pool connection. The jump at
10,000 subscribers is mostly that wait, because the subscribers take CPU
from everything else.

Where an update's queries go (1,000-subscriber leg, before subtracting the
baseline): `oban_jobs` 30, `field_definitions` 24, `posts` 7, `posts_versions`
6, `reference_edges` 5, `published_artifacts` 4, `propagations` 3, plus about
53 raw SQL statements with no Ecto source. The `field_definitions`
reads, 24 per update, are the largest share that is Kiln's own and not
Oban's.

**The story edit.** After each leg, one live title edit of the story:

| Updates referencing the story | Re-fired | Edit (ms) | Last re-fire (ms) | Firing queue max | Feed events | Queries | Commits |
|---|---|---|---|---|---|---|---|
| 513 | 513 | 51.6 | 1,723.7 | 214 | 1 | 15,323 | 10,507 |
| 503 | 503 | 29.0 | 1,556.9 | 181 | 1 | 15,004 | 9,559 |
| 486 | 486 | 32.7 | 1,440.5 | 141 | 1 | 14,505 | 10,407 |

Every update embeds a snapshot of the story (its title and slug) through
the reference, so every update re-fires. The feed carries one `updated`
event for the story, whose `affected` list names all of them.
`References.affected/1` does not cap that list, so one event carries every
update.

These runs predate the bounded re-fire wave (#3632, 1.15.0), and it does not
change this row: a title edit changes every update's artifact, so every update
still re-fires. What changed is past the first hop. An update whose artifact
comes out unchanged no longer passes the wave on, no job runs more than four
hops from the story, and the re-fires run below editors' saves on the
`firing` queue. Not re-measured.

### What it means for a live blog

- **Publishing updates is cheap.** One fire and one feed event per update,
  with the parent untouched: there is no re-fire storm to coalesce. The
  parent's reverse field is read at delivery time, not fired into its
  artifact.
- **Don't touch the story per update.** If an editor (or a plugin) edits the
  story every time it posts, say to bump a "last updated" field, each edit
  re-fires every update so far: 500 updates means about 500 fires and
  10,000 commits per edit. At one edit every 3 s that would keep the firing
  queue continuously busy. Put "latest update" state on the updates, or read
  it at delivery time. If the plan does need a per-update parent write, it
  needs the re-fire wave coalesced first.
- **The feed event can arrive before the artifact.** The feed is sent when
  the publish commits; the fire runs afterwards in Oban (p50 about 7 ms
  later in these runs). A client that fetches the artifact as soon as it
  sees the event can get the live-render fallback, which serves the same
  content.
- **Fan-out to many subscribers belongs off the publish path** (#2083).
  With 1,000 in-BEAM subscribers the cost is lost in the noise. With
  10,000 it multiplied publish latency by ten. A bare `Phoenix.PubSub`
  broadcast to 10,000 idle processes takes about 20 ms, and about 90 ms when
  each does a little work per event. Real transports do more per event than
  these subscribers do. Moving the sends to a relay removed the tail but not
  the whole cost; see below.

### With the feed relay

`KilnCMS.Delivery.Feed.publish/4` no longer delivers to this node's
subscribers itself: it hands the event to the site's relay
(`KilnCMS.Delivery.Feed.Relay`) in one cast, and the relay broadcasts it
locally. Remote nodes still get one send each from the publisher.

Measured on 2026-11-06/07 on the `feat/2083-feed-relay` branch, same machine,
with `BENCH_DURATION=600 BENCH_SUBSCRIBERS=0,10000
scripts/benchmarks/live_blog.sh`. Both legs ran in the same session.
**These are 10-minute legs**, against 30 minutes for the table above, so
compare them with each other first and with the `main` figures only roughly.

Milliseconds. "Feed event" now runs from publish start to the hand-off to
the relay, not to the broadcast.

| Feed subscribers | Updates | Publish p50 / p95 / p99 | Fire p95 | Feed event p95 | Last subscriber p50 / p95 |
|---|---|---|---|---|---|
| 0 | 171 | 24.8 / 32.9 / 36.9 | 60.8 | 52.9 | – |
| 10,000 | 170 | 108.6 / 123.5 / 143.1 | 152.7 | 49.5 | 138.3 / 149.2 |

On `main` (the table above) the 10,000-subscriber leg had publish p95
356.8 ms and p99 1,473.8 ms, and the 0-subscriber leg p95 35.9 ms.

- **The send loop is off the publisher.** The hand-off happens about the
  same time into the publish at both sizes (feed event p95 52.9 and 49.5 ms),
  so the publisher no longer pays per subscriber to deliver.
- **The tail is gone.** 10,000-subscriber publish p99 fell from 1,473.8 ms
  to 143.1 ms.
- **The goal of #2083 is not met.** It asked for 10,000-subscriber publish
  p95 within noise of the 0-subscriber leg; it is 123.5 ms against 32.9 ms.
  After the hand-off, the rest of the publish (the other `after_transaction`
  hooks, the reply) waits in the scheduler run queues behind 10,000
  subscribers made runnable at once, each of which updates one shared ETS
  counter. Fire p50 rises the same way, from 47 to 141 ms: the whole node
  is busy for about 140 ms per event, not just the publisher.
- **What could close the gap.** Pacing the relay's local fan-out in chunks,
  or having the transports pace or batch delivery. The first is now done;
  see the next section.

### With a paced relay

The relay now sends to at most 1,000 subscribers at a time and pauses 1 ms
between chunks (`KilnCMS.Delivery.Feed.Relay`, "Paced fan-out"), so the
subscribers an event wakes never fill the run queues all at once.

First, a stand-alone model of the problem, on 2026-12-11, on the same
machine while it was heavily shared (load average about 60): a bare `Phoenix.PubSub`,
10,000 subscribers that each update one shared ETS counter per event (as the
benchmark's do), and a "publisher" that hands the event to a relay process
and then makes 30 message round trips, standing in for the rest of the
publish. 40 events per row; milliseconds.

| Relay sends | Publisher's remaining work p50 / p95 | Last subscriber p50 / p95 |
|---|---|---|
| all at once (before) | 0.06 / 358.4 | 449.5 / 898.4 |
| 1,000 at a time, 1 ms pause | 0.04 / 0.2 | 454.0 / 1,106.1 |

The publisher's tail behind the fan-out is gone; the last subscriber's
latency did not measurably change on a machine this loaded (it is dominated
by the subscribers' own work, and the nine pauses add about 10–20 ms).

**The live-blog benchmark**, re-run on 2026-12-11 with
`BENCH_SUBSCRIBERS=0,10000 scripts/benchmarks/live_blog.sh`: 30-minute legs
(as in the first table), both in one session, same machine, Erlang/OTP 29,
Elixir 1.20.5. Load average 2–5 at the start, up to 14 by the end of the
10,000 leg. Milliseconds.

| Feed subscribers | Updates | Publish p50 / p95 / p99 | Fire p50 / p95 | Feed event p95 | Last subscriber p50 / p95 |
|---|---|---|---|---|---|
| 0 | 509 | 30.9 / 81.9 / 136.2 | 56.4 / 127.5 | 114.9 | – |
| 10,000 | 502 | 42.8 / 83.9 / 341.9 | 107.3 / 185.9 | 51.7 | 123.5 / 200.6 |

- **Publish p95 is within noise of the 0-subscriber leg** (83.9 against
  81.9 ms), which is #2083's goal. Before pacing it was 123.5 against
  32.9 ms; on `main` before the relay, 356.8 against 35.9 ms.
- **The baseline was noisier than in earlier runs.** The 0-subscriber leg's
  p95 is 82 ms here against 33–36 ms before: during it a backlog of
  undeliverable mail jobs (no mail server is configured in the benchmark)
  kept retrying, and other queues peaked at 669 jobs against 13 in the
  10,000 leg. Read the p95 match with that in mind.
- **Some cost is left at the median and in the tail.** Publish p50 is 12 ms
  higher and p99 206 ms higher with 10,000 subscribers, and fire p50 roughly
  doubles: the subscribers' own work still takes CPU from the node, only no
  longer all at once in front of the publisher.

### Change feed over SSE: fan-out

The numbers above are for subscribers inside the BEAM. `GET /api/feed`
(#2275, [api.md → Change feed (SSE)](api.md#change-feed-sse)) puts the feed
on the network: each SSE connection is one request process subscribed to the
site's topic, and the publisher encodes each event's frame and signs its ids
once, so a stream only writes bytes it was handed. This measures what N real
connections cost one node, and how long a publish takes to reach the last of
them.

Measured on the #2275 branch with
[`scripts/benchmarks/feed_sse.sh`](https://github.com/The-Verscienta/kiln_cms/blob/main/scripts/benchmarks/README.md#change-feed-over-sse).

| | |
|---|---|
| Machine | Apple Mac17,8, 18 cores, 24 GB, macOS 27.3; server, client and PostgreSQL on the same machine |
| Build | `MIX_ENV=prod`, `POOL_SIZE=10`, its own database, no corpus (the feed's per-event work does not read one) |
| Client | A second BEAM node on the same machine opening N connections with Mint over loopback, one process each, as an `EventSource` would: `Accept: text/event-stream`, no credential, so every stream gets the anonymous view |
| Load | 30 posts created and published through the domain actions as an admin, 1 s apart, per leg. Every publish reached every connection in every leg |

Milliseconds, except memory. "Publish call" is the RPC that creates and
publishes the post; the feed's own work (the anonymous decision, the
exposure write, encoding the frame) runs inside it, after the commit.
"First client" and "last client" run from just before that call to the first
and the last connection parsing the post's `event: published`. Memory per
connection is the server's total BEAM memory with N streams open, less the
total before, over N; and the mean memory of one stream's request process.

| Connections | Open all (ms) | Publish call p50 / p95 | First client p50 / p95 | Last client p50 / p95 / max | Memory per connection: BEAM total / stream process |
|---|---|---|---|---|---|
| 1,000 | 79 | 44 / 67 | 33 / 50 | 45 / 68 / 165 | 29 KB / 23 KB |
| 5,000 | 412 | 84 / 135 | 25 / 39 | 85 / 143 / 163 | 25 KB / 22 KB |
| 10,000 | 782 | 156 / 174 | 40 / 53 | 172 / 196 / 212 | 24 KB / 22 KB |

- **10,000 open streams cost about 240 MB** on the node, and an event
  reaches the last of them within about 200 ms (p95 196 ms).
- **The publish call grows with N**: from 44 to 156 ms at the median. The
  likeliest cause is the same as in [With the feed relay](#with-the-feed-relay):
  10,000 processes made runnable at once delay everything else on the node,
  and here the client's 10,000 processes compete for the same cores. That is
  not proven; a run with the client on another machine would separate the
  two.
- **The publisher does more per event.** Each document event now costs about
  two or three extra queries after the commit (the anonymous decision and
  the exposure record). This benchmark does not isolate that cost.
- **An idle stream is small only because it collects its garbage once.**
  Earlier runs of this benchmark measured up to 265 KB per connection: the
  list the per-client cap lookup returned stayed on each idle stream's heap,
  which may not collect again for hours. Counting the client's streams
  instead of listing them, and one garbage collection once the stream is
  live, brought it to the figures above.
- **Not measured:** streams behind a real network or proxy, resumes (each
  replays from the database, at most 8 at once per node), and a cluster. The
  stream caps are per node: 20,000 by default.

### Rerunning

```bash
scripts/benchmarks/live_blog.sh                                         # ~1 h 45 min
BENCH_DURATION=120 BENCH_SUBSCRIBERS=0,1000 scripts/benchmarks/live_blog.sh   # a smoke run
BENCH_CONNECTIONS=1000,5000,10000 scripts/benchmarks/feed_sse.sh       # the SSE fan-out table
```

## Content tree: moving a large subtree

Moving a section in the content tree (D21, #1597) re-derives the
`[ancestors]` path alias of every document beneath it, in one background job
(`RegenerateSubtreeAliases`), so the editor's save never waits for it. D21
bounded that fan-out but never measured it; #1903 did, on a dynamic type with
50,000 documents and a published section of 100, 1,000 and 10,000.

Measured on 2026-10-28, `main` at `1a9637394` against the #1903 branch at
`8198d0a79`, with
[`scripts/benchmarks/subtree_move.sh`](https://github.com/The-Verscienta/kiln_cms/blob/main/scripts/benchmarks/README.md#subtree-move-benchmark).

**In short:**

- **The cost is the rewrites, and it is linear.** Each document moved costs
  one `:update` through the type: a 301, a version, a re-fire, about 29
  queries. That is 6–9 ms a document, so a 1,000-document section settles in
  about 6 s and a 10,000-document one in about a minute.
- **The read no longer depends on the type's size.** Before #1903 the job read
  `(id, parent_id, slug)` for every row of the storage table, twice: once in
  the worker and again in `SlugRegeneration`. For a dynamic type that is every
  entry of every dynamic type in the site. That cost 300–350 ms at 50,000 rows
  whatever the subtree's size. The recursive CTE reads the subtree alone:
  3 ms for 100 documents, 33 ms for 10,000.
- **Memory dropped by an order of magnitude.** The old job held both
  whole-type reads: 125–180 MB peak in the job's process, about 300 MB of BEAM
  growth. Now the peak is 2 MB for 100 documents and 27 MB for 10,000.
- **No chunking needed.** The job never holds a transaction across the
  subtree (each rewrite commits on its own), a crash retries idempotently (a
  rewritten alias already matches its new derivation and is skipped), and
  nothing waits on it except the old paths' redirects, which serve throughout.
  Past roughly 50,000 documents in one moved subtree (several minutes of job)
  it would be worth splitting the job per child. No site Kiln knows of has a
  section that large.

### How it was measured

| | |
|---|---|
| Machine | Apple M5 Pro, 18 cores, 24 GB, macOS; Kiln and PostgreSQL 17.10 on the same machine |
| Other load | Shared with other work: load average 9–14 at the start of each run |
| Build | `MIX_ENV=prod`, Erlang/OTP 29, Elixir 1.20.4, `POOL_SIZE=10`, lean build (no ML) |
| Database | Its own, created for the run and dropped after it |
| Tree | A dynamic type with `alias_pattern: "/[ancestors]/[slug]"`. The section and its subtree are published (children of 100, two levels deep); the rest of the 50,000 are draft roots. Every alias is what the pattern derives where the document sits |
| Move | The section is re-parented under another root, then the job runs in a task exactly as Oban runs it |

### Results

Milliseconds unless marked. "Queues idle" runs from the job's start until no
Oban job is available or executing: the re-fires and index updates the
rewrites enqueued. Queries and their time are the job's own process.

| Subtree | Build | Read (whole type) | Read (subtree CTE) | Job | Per document | Queues idle | Redirects | Queries | Query time | Job peak | BEAM growth |
|---|---|---|---|---|---|---|---|---|---|---|---|
| 100 | before | 332 ×2 | – | 1,503 | 15.0 | 1,611 | 100 | 2,904 | 437 | 180 MB | 297 MB |
| 100 | after | – | 3.2 | 731 | 7.3 | 838 | 100 | 2,905 | 366 | 1.7 MB | 25 MB |
| 1,000 | before | 340 ×2 | – | 6,918 | 6.9 | 7,025 | 1,000 | 29,022 | 2,825 | 180 MB | 329 MB |
| 1,000 | after | – | 5.4 | 5,724 | 5.7 | 5,831 | 1,000 | 29,023 | 2,672 | 4.5 MB | 21 MB |
| 10,000 | before | 350 ×2 | – | 86,411 | 8.6 | 86,527 | 10,000 | 290,202 | 41,791 | 126 MB | 285 MB |
| 10,000 | after | – | 32.8 | 63,432 | 6.3 | 63,544 | 10,000 | 290,203 | 29,720 | 27 MB | 89 MB |

Every document in the subtree was rewritten and left one redirect, on both
builds. The difference in job time between the builds is within the noise of
a shared machine except at 100 documents, where the two whole-type reads were
most of the job. The memory columns are not noise.

### Rerunning

```bash
scripts/benchmarks/subtree_move.sh                                     # ~10 min
BENCH_ROWS=2000 BENCH_SUBTREES=100,500 scripts/benchmarks/subtree_move.sh   # a smoke run
```

## Headless API p95 under 50 ms

**Partly met.** Measured on 2026-09-27 against `main` at `1cc4d3c83`
(v0.12.0), with the benchmark in
[`scripts/benchmarks/`](https://github.com/The-Verscienta/kiln_cms/tree/main/scripts/benchmarks).

- **Met** for content delivery and the JSON:API and GraphQL reads, at every
  concurrency tried: the fired artifact (`/api/content/:type/:slug`) and both
  by-slug reads stay under 7 ms p95 with 50 concurrent clients. The JSON:API
  list page is the slowest of them, at 40–43 ms p95 with 50 clients.
- **Missed** by search: a typical query is inside the target for a single
  client (24–28 ms p95) and outside it from 10 concurrent clients (41–101 ms);
  a query for a word nearly every document contains misses even alone
  (51–79 ms). With 50 clients it takes 0.6–1.2 s, and an earlier run returned
  `500`s from pool exhaustion. The causes, with the profile and `EXPLAIN`
  output, are in #1712.
- **Met** by the sync API's initial page since #1713 (re-measured
  2026-10-02): 3.6–14.1 ms p95 with 10 concurrent clients, where it took
  31–57 ms. With 50 it is met warm (13–47 ms) and still missed cold
  (220–237 ms), when every client finds the artifact cache freshly flushed
  at once. See [Sync initial page, after #1713](#sync-initial-page-after-1713).

The plan's wording is "for typical queries". A reader who counts search as
typical should read this as *missed*.

### How it was measured

| | |
|---|---|
| Machine | Apple M5 Pro, 18 cores, 24 GB, macOS; client, server and PostgreSQL 17 on the same machine |
| Other load | Shared with other work. Load average 9–24 during the recorded run (15–65 during an earlier run, below) |
| Build | `MIX_ENV=prod mix phx.server`, Erlang/OTP 29, Elixir 1.20.1, `POOL_SIZE=10` (the production default), logging at `:info`, lean build (no ML) |
| Database | Its own, created for the run and dropped after it |
| Corpus | 500 pages, 1,500 posts and 200 drafts through the domain actions, 12 categories, 40 tags; 8,000 fired artifacts. Text mixes 70 common words with 3,000 rare ones |
| Load | Closed loop at 1, 10 and 50 concurrent clients. Cold: in-BEAM caches flushed, then 500 requests over distinct keys. Warm: 200 warm-up requests, then 2,000 over the same 50 keys |
| Rate limits | Raised through `config :kiln_cms, KilnCMSWeb.RateLimit, limits:` on the running node; nothing disabled in code |
| Latency | Server side: `[:phoenix, :endpoint, :stop]`, the whole endpoint including rate limiting and tenant resolution. Client p95 is shown for comparison |

### Results

Milliseconds. "Non-200" counts every response that was not a `200`,
including GraphQL answers carrying `errors`; there were none in this run.

| Endpoint | Cache | C | Requests (non-200) | req/s | Server p50 | Server p95 | Server p99 | Client p95 |
|---|---|---|---|---|---|---|---|---|
| jsonapi_list | cold | 1 | 500 (0) | 86 | 9.9 | 11.2 | 14.5 | 12.6 |
| jsonapi_list | warm | 1 | 2000 (0) | 99 | 9.1 | 10.3 | 11.3 | 11.5 |
| jsonapi_list | cold | 10 | 500 (0) | 872 | 9.8 | 12.2 | 14.6 | 14.3 |
| jsonapi_list | warm | 10 | 2000 (0) | 843 | 10.4 | 12.0 | 14.4 | 13.7 |
| jsonapi_list | cold | 50 | 500 (0) | 1020 | 23.3 | 40.3 | 44.5 | 68.6 |
| jsonapi_list | warm | 50 | 2000 (0) | 1083 | 25.3 | 42.7 | 53.9 | 62.7 |
| jsonapi_by_slug | cold | 1 | 500 (0) | 325 | 2.2 | 3.3 | 3.8 | 4.3 |
| jsonapi_by_slug | warm | 1 | 2000 (0) | 351 | 2.1 | 2.6 | 3.1 | 3.4 |
| jsonapi_by_slug | cold | 10 | 500 (0) | 2769 | 2.4 | 2.9 | 3.3 | 4.2 |
| jsonapi_by_slug | warm | 10 | 2000 (0) | 2868 | 2.4 | 3.0 | 3.3 | 4.1 |
| jsonapi_by_slug | cold | 50 | 500 (0) | 4202 | 2.8 | 6.7 | 7.2 | 15.4 |
| jsonapi_by_slug | warm | 50 | 2000 (0) | 4589 | 2.5 | 3.2 | 3.6 | 12.5 |
| graphql_list | cold | 1 | 500 (0) | 293 | 2.3 | 3.2 | 3.7 | 4.0 |
| graphql_list | warm | 1 | 2000 (0) | 314 | 2.5 | 3.7 | 4.1 | 4.6 |
| graphql_list | cold | 10 | 500 (0) | 3567 | 1.8 | 2.9 | 3.9 | 4.2 |
| graphql_list | warm | 10 | 2000 (0) | 3890 | 1.5 | 2.2 | 2.8 | 3.2 |
| graphql_list | cold | 50 | 500 (0) | 5167 | 1.8 | 6.0 | 6.5 | 10.9 |
| graphql_list | warm | 50 | 2000 (0) | 4931 | 1.7 | 5.4 | 6.9 | 19.0 |
| graphql_by_slug | cold | 1 | 500 (0) | 550 | 1.0 | 1.5 | 1.7 | 2.4 |
| graphql_by_slug | warm | 1 | 2000 (0) | 576 | 1.0 | 1.4 | 1.6 | 2.2 |
| graphql_by_slug | cold | 10 | 500 (0) | 4967 | 1.0 | 1.4 | 2.4 | 2.4 |
| graphql_by_slug | warm | 10 | 2000 (0) | 4994 | 1.0 | 1.3 | 1.5 | 2.4 |
| graphql_by_slug | cold | 50 | 500 (0) | 7772 | 1.1 | 1.6 | 2.0 | 6.9 |
| graphql_by_slug | warm | 50 | 2000 (0) | 7117 | 1.1 | 1.9 | 2.9 | 7.9 |
| content_by_slug | cold | 1 | 500 (0) | 380 | 1.7 | 2.2 | 3.4 | 3.2 |
| content_by_slug | warm | 1 | 2000 (0) | 1144 | 0.2 | 0.3 | 0.3 | 1.1 |
| content_by_slug | cold | 10 | 500 (0) | 3527 | 1.6 | 2.4 | 3.7 | 3.5 |
| content_by_slug | warm | 10 | 2000 (0) | 7908 | 0.1 | 0.2 | 0.3 | 1.7 |
| content_by_slug | cold | 50 | 500 (0) | 3682 | 1.9 | 5.7 | 7.6 | 17.3 |
| content_by_slug | warm | 50 | 2000 (0) | 7464 | 0.1 | 0.2 | 0.3 | 7.4 |
| search | cold | 1 | 500 (0) | 46 | 19.6 | 28.4 | 32.2 | 29.5 |
| search | warm | 1 | 2000 (0) | 56 | 16.0 | 24.5 | 27.0 | 25.4 |
| search | cold | 10 | 500 (0) | 367 | 22.8 | 41.0 | 49.5 | 42.3 |
| search | warm | 10 | 2000 (0) | 144 | 77.9 | 100.8 | 110.3 | 101.8 |
| search | cold | 50 | 500 (0) | 112 | 469.2 | 690.3 | 697.4 | 692.6 |
| search | warm | 50 | 2000 (0) | 118 | 425.7 | 595.1 | 693.1 | 596.0 |
| search_common | cold | 1 | 500 (0) | 19 | 47.9 | 79.3 | 100.3 | 80.2 |
| search_common | warm | 1 | 2000 (0) | 25 | 38.8 | 51.3 | 56.7 | 52.5 |
| search_common | cold | 10 | 500 (0) | 110 | 98.9 | 139.1 | 151.8 | 140.0 |
| search_common | warm | 10 | 2000 (0) | 76 | 129.1 | 198.2 | 243.8 | 199.0 |
| search_common | cold | 50 | 500 (0) | 78 | 694.4 | 919.6 | 921.1 | 924.5 |
| search_common | warm | 50 | 2000 (0) | 60 | 824.1 | 1203.9 | 1354.5 | 1205.7 |
| sync_initial | cold | 1 | 500 (0) | 73 | 8.6 | 12.7 | 43.1 | 16.5 |
| sync_initial | warm | 1 | 2000 (0) | 80 | 8.5 | 11.4 | 13.4 | 15.7 |
| sync_initial | cold | 10 | 500 (0) | 335 | 18.4 | 56.6 | 100.7 | 61.4 |
| sync_initial | warm | 10 | 2000 (0) | 446 | 15.2 | 31.2 | 52.5 | 36.1 |
| sync_initial | cold | 50 | 500 (0) | 394 | 93.9 | 270.8 | 318.7 | 278.2 |
| sync_initial | warm | 50 | 2000 (0) | 357 | 119.5 | 214.2 | 272.0 | 224.2 |

The surfaces are the anonymous reads a headless front end makes:

- `jsonapi_list`: `GET /api/json/posts/published?page[limit]=20&page[offset]=N`
- `jsonapi_by_slug`: `GET /api/json/posts/by-slug/:slug?locale=en`
- `graphql_list`, `graphql_by_slug`: `POST /gql` with `publishedPosts(limit: 20, offset: N)` and `postBySlug(slug:, locale: "en")`
- `content_by_slug`: `GET /api/content/post/:slug`, the fired JSON artifact
- `search`: `GET /api/search?q=` a rare word, which a handful of documents contain
- `search_common`: the same with a common word, which nearly every document contains
- `sync_initial`: `GET /api/sync?initial=true&limit=100&type=post|page`

Only the fired artifact reads through an in-BEAM cache, so it is the one
surface where cold and warm differ much: 1.7–1.9 ms p50 cold, 0.1–0.2 ms
warm. The others read PostgreSQL on every request, and their cold and warm
rows differ mostly by noise. Search is the exception in the other
direction: its warm runs repeat the same 50 queries, and its per-query
analytics upsert makes concurrent identical searches wait on one row (#1712).

### Sync initial page, after #1713

Re-measured on 2026-10-02 with the same script, machine and corpus, and only
the sync surface (`BENCH_ENDPOINTS=sync_initial BENCH_PROFILE=sync_initial`).
The machine was busier than on 2026-09-27, and busier during the "after"
runs than the "before" one; the load average is in each row.

Server p95 in milliseconds:

| Cache | C | Before (`cb1bd4f53`) | After, run 1 | After, run 2 |
|---|---|---|---|---|
| cold | 1 | 25.9 | 5.2 | 10.5 |
| warm | 1 | 38.0 | 4.7 | 5.6 |
| cold | 10 | 46.5 | 3.7 | 14.1 |
| warm | 10 | 33.7 | 3.6 | 6.5 |
| cold | 50 | 305.2 | 237.3 | 220.2 |
| warm | 50 | 341.1 (86 × `503`) | 12.9 | 46.7 |
| load average | | 17–20 | 19–36 | 37–46 |

"After, run 1" is the change without the batched artifact read below, and
"run 2" the change as merged. Throughput from 10 clients went from 263–345
to 633–1,449 requests a second.

The serial in-process profile (`BENCH_PROFILE=sync_initial`, 20 requests)
went from 13.6 ms and 4.3 queries a request to 3.3–6.5 ms and 2 queries.
What changed:

- **No re-encoding.** Jason's string escaper, `escape_json_chunk`, had most of
  the own time (9.0 M calls over 20 requests; 215 k after). Each request decoded 100
  stored artifacts and encoded them again. The artifact cache now keeps each
  body's JSON beside it, written in the same insert, and a page embeds it as a
  `Jason.Fragment`.
- **No exposure upsert for rows already there.** The `sync_exposures` bulk
  upsert (2.1 ms a request) took a row lock on every row of the page, so
  concurrent requests for one page waited on each other while holding a
  connection. The page now reads which ids are recorded (0.3–0.6 ms) and
  writes only the rest. The warm 50-client run before the change had 86
  `503`s (pool-queue drops); neither run after it had any.
- **One artifact query per type on a cold page**, not one per document.

The `posts` read was not the problem: `EXPLAIN (ANALYZE, BUFFERS)` at the
corpus scale (1,700 posts, after `ANALYZE`) walks `posts_pkey` in id order and
stops after 110 rows, 0.7 ms, 113 buffers. No index was added.

What remains is the cold 50-client case: 50 requests that all find the
cache empty read and encode the same 100 artifacts at once.

### A second run

An earlier run of the same benchmark, at load average 15–65, gave the same
shape with wider spread. JSON:API list p95 was 11–30 ms, the by-slug reads
and GraphQL 1.6–28 ms, the fired artifact 0.2–3.1 ms, search (common
words only, in that run) 57–61 ms alone and 1.6–2.0 s with 50 clients, when
701 of 2,000 requests failed (586 `500`s from `DBConnection` queue drops,
115 client-side errors). Sync's initial page was 30–33 ms alone and
201–238 ms with 50 clients. Load on the machine moves every number; the
pass/miss verdicts did not change.

### Search, after #1725

Re-measured on 2026-10-02 with the same harness, the same corpus and the same
settings as above, `BENCH_ENDPOINTS=search,search_common`. Each "before" is
`main` at `cb1bd4f53`, each "after" is the #1725 branch; the two ran back to
back, twice, in both orders, on the same machine. Load average 10–15 during
both pairs (an earlier attempt at 40–67 is not recorded: at that load the
numbers tracked the machine, not the code).

Server p95, milliseconds, first pair (before, then after) / second pair
(after, then before):

| Endpoint | Cache | C | Before | After |
|---|---|---|---|---|
| search | cold | 1 | 45.2 / 26.0 | 14.0 / 15.0 |
| search | warm | 1 | 48.1 / 25.9 | 13.5 / 15.4 |
| search | cold | 10 | 116.4 / 94.5 | 18.3 / 18.8 |
| search | warm | 10 | 226.6 / 98.9 | 48.1 / 47.6 |
| search | cold | 50 | 576.2 / 337.8 | 196.5 / 201.8 |
| search | warm | 50 | 792.7 / 353.7 | 202.3 / 210.3 |
| search_common | cold | 1 | 44.1 / 39.5 | 18.9 / 17.4 |
| search_common | warm | 1 | 36.1 / 36.3 | 16.8 / 16.5 |
| search_common | cold | 10 | 121.5 / 119.6 | 25.7 / 50.5 |
| search_common | warm | 10 | 128.6 / 128.6 | 55.4 / 59.4 |
| search_common | cold | 50 | 529.1 / 508.8 | 225.7 / 229.0 |
| search_common | warm | 50 | 597.7 / 574.0 | 222.8 / 231.1 |

Every request answered `200` in all four runs. The profile
(`BENCH_PROFILE=search,search_common`, 20 serial requests) went from 13
queries and 33 ms wall per search to 10 queries and 15–19 ms.

What changed (#1725):

- **The query is parsed once per statement, not once per row.** Postgres
  runs a prepared statement on a generic plan after five executions on a
  connection, and there the query text is a parameter: every
  `plainto_tsquery(kiln_regconfig($2), $3)` in the keyword filter's recheck
  and in both `ts_rank` calls was evaluated for every matching row. Wrapped
  in a scalar `(SELECT …)` each is an InitPlan, run once. The posts keyword
  leg for a word on 1,500 posts: 17–24 ms on a generic plan before, 5 ms
  after, measured with `PREPARE`/`EXECUTE` under `plan_cache_mode =
  force_generic_plan`. The ranking itself was never the cost (a custom plan
  ranks the same 1,500 rows in about 8 ms), so the candidate set was left
  whole and the results are unchanged.
- **No entries section on a site with no dynamic type.** Three reads per
  search, whose hits the endpoint always dropped there.

Still missing the target: a common word from 10 concurrent warm clients
(55–59 ms) and everything at 50 clients. What is left per search is mostly
`ts_headline` for the highlight (about 2 ms per ten documents, parsing the
text) and the keyword legs' detoasting of every matching row's
`search_vector`, both proportional to the work rather than wasted.

### Rerunning

```bash
scripts/benchmarks/api_latency.sh                      # ~10 min on a warm _build/prod
BENCH_PROFILE=search,sync_initial scripts/benchmarks/api_latency.sh
```

[`scripts/benchmarks/README.md`](https://github.com/The-Verscienta/kiln_cms/blob/main/scripts/benchmarks/README.md)
lists every knob. A laptop is not a production server: read these numbers as
an order of magnitude and as a regression baseline, not as capacity.
Compare with the delivery baseline in [`performance.md`](performance.md#baseline),
which measured a single hot document.

## Custom-field filters at 100k rows

**Measured for #2291; not a v1.0 metric.** Does a GIN index on `custom_fields`
speed up `custom_filter` / `custom_sort`, and what does it cost? Measured on
2026-11-06 against the work tree of #2291 (not yet released).

### What was found

- With the old `(custom_fields -> name) = value` predicate the index is
  **never used** (variant b below: every plan is a sequential scan or the
  published-feed index). The predicate is now `custom_fields @>
  jsonb_build_object(name, value)` for positive `eq` / `in` (and the list and
  media/reference equivalents), which a GIN `jsonb_path_ops` index serves.
- With both, a selective filter drops from about 40 ms to about 3 ms (page of
  20, 100,000 rows in the big tenant). The planner still picks the index at 30%
  and 50% selectivity, at about the cost of the sequential scan it replaces: no
  regression showed up there, within the noise of this run.
- A forced generic plan (`plan_cache_mode = force_generic_plan`) keeps using
  the index, so the bound field name does not defeat it after the fifth
  execution.
- Not accelerated, and not meant to be: `not_eq`, `gt`/`gte`/`lt`/`lte`,
  `ilike`, `null`, `custom_sort` (all sequential scans in every variant).
  `not_eq` is deliberately left on the old `->` form: an absent key must stay
  excluded from it.
- The index is 13.6 MB per 52 MB of heap, per content table. Bulk insert and
  bulk `custom_fields` updates of 20,000 rows ran roughly 25% slower with it
  (medians of three rounds); 200 saves through `update_page` were 10-35%
  slower, inside the run-to-run noise. `custom_fields` is rewritten on every
  save, so no update is a heap-only tuple once it is indexed.

### How it was measured

| | |
|---|---|
| Machine | Apple M5 Pro, macOS; client and PostgreSQL 17 on the same machine |
| Other load | **Heavy.** Load average 70+ from other sessions during the run; absolute times are inflated and p95 has outliers. Read the ratios, and rerun on a quiet host |
| Build | `MIX_ENV=test`, plain connection pool of 10, 4 schedulers, lean build |
| Database | Its own, `kiln_cms_test_bench_cf`, dropped after the run |
| Corpus | 100,000 pages and 100,000 entries cloned in SQL from one published row; 5 tenants (80% in the big one); 5% of rows with wrong types and most keys absent; string, boolean, integer, date, multiple select and media fields |
| Queries | Each through `list_published_pages` / `list_published_entries` with `custom_filter` / `custom_sort`, a page of 20, 200 timed runs. The plan is `EXPLAIN (ANALYZE)` of the SQL the read ran, once as planned and once with a forced generic plan |
| Variants | a: no index. b: GIN `jsonb_path_ops`. Each on the old and on the containment predicate. The index exists only in the bench database |

### Results

Pages, big tenant, p50 / p95 ms:

| Query | a, `->` | b, `->` + GIN | a, `@>` | c, `@>` + GIN |
|---|---|---|---|---|
| eq, 1 row | 40.7 / 62.0 | 43.5 / 63.6 | 46.8 / 62.3 | **2.6 / 3.4** |
| eq, 30% (grade) | 43.3 / 60.9 | 49.4 / 63.7 | 63.7 / 77.9 | 32.1 / 174.8 |
| eq, boolean 50% | 50.7 / 203.3 | 50.5 / 61.5 | 73.8 / 184.9 | 44.2 / 53.3 |
| `in` of 3 (15%) | 76.9 / 102.2 | 69.6 / 86.3 | 88.1 / 167.9 | **20.3 / 27.7** |
| list contains, rare | 30.7 / 52.3 | 34.2 / 104.8 | 58.5 / 81.6 | **2.7 / 4.1** |
| list contains, 16% | 32.3 / 94.7 | 41.8 / 59.2 | 63.6 / 148.1 | 25.3 / 31.1 |
| media id, 1 row | 25.8 / 31.9 | 30.6 / 46.3 | 72.4 / 92.6 | **2.6 / 3.2** |
| range, 1% | 30.8 / 45.4 | 23.8 / 35.5 | 28.9 / 36.4 | 20.8 / 24.4 |
| `not_eq` | 64.8 / 80.5 | 36.2 / 65.9 | 53.1 / 58.5 | 30.3 / 43.3 |
| sort, limit 20 | 43.6 / 112.7 | 45.0 / 79.7 | 44.7 / 68.5 | 53.7 / 116.2 |

The entries tier and the small tenant follow the same shape; the full tables
are what the script prints. The small tenant is already fast without the
index (5-11 ms), because the planner seeks by slug or tenant there.

### Rerunning

```bash
MIX_ENV=test MIX_TEST_PARTITION=_bench_cf mix ash.setup
CF_VARIANT=a MIX_ENV=test MIX_TEST_PARTITION=_bench_cf mix run --no-start scripts/benchmarks/custom_fields_index.exs
CF_VARIANT=b MIX_ENV=test MIX_TEST_PARTITION=_bench_cf mix run --no-start scripts/benchmarks/custom_fields_index.exs
dropdb kiln_cms_test_bench_cf
```

The first run seeds (about a minute); each run takes about ten minutes, most
of it the write section. Knobs (`CF_ROWS`, `CF_RUNS`, `CF_WRITE_ROWS`,
`CF_WRITE_UPDATES`) are listed at the top of the script. Use `--no-start`: the
test config's sandbox pool drops a connection held for 120 s.

## Range and sort indexes for custom fields

**Measured for #2359; not a v1.0 metric.** What do the optional btrees of
`config :kiln_cms, :indexed_custom_fields` buy, and what do they cost?
Measured on 2026-11-10, PostgreSQL 17 on an Apple laptop with other sessions
running, so read the ratios.

| | |
|---|---|
| Table | A stand-in with the columns the queries touch (`id`, `org_id`, `title`, `custom_fields`, `archived_at`), not the real `pages`: 100,000 rows, 80% in the big tenant, `price` (0-100,000) and `rating` (0-50) integers, a GIN `jsonb_path_ops` index. The real table is wider, so a scan there costs more |
| Indexes | `(org_id, <CASE expression> ASC NULLS LAST)` and `DESC NULLS LAST` for `price` and `rating`: four btrees |
| Queries | The SQL Kiln issues for `custom_filter[price][gt]=99000` (849 rows) and `custom_sort=-price` with a page of 20, in the big tenant, `EXPLAIN (ANALYZE)` |

| | Without | With |
|---|---|---|
| range, 849 rows | 17.4 ms (Seq Scan) | 0.6 ms (Bitmap Index Scan) |
| sort, limit 21 | 16.9 ms (parallel Seq Scan, top-N sort) | 1.2 ms (Index Scan, Incremental Sort) |
| size | heap 16 MB, GIN 6.2 MB | each btree 5.8 MB (about 36% of the heap) |
| 20,000 saves leaving the field alone | 115 ms (GIN only) | 683 ms (GIN + 4 btrees) |
| 100,000 inserts | 941 ms (GIN only, empty table) | 1,613 ms (GIN + 4 btrees, 100,000 rows present) |

The Kiln test (`test/kiln_cms/cms/custom_field_range_index_test.exs`, tag
`table_lock`) asserts the same plans on 20,000 real rows of `pages` and
`entries` at default planner settings, replaying the issued SQL as a prepared
statement ten times and, for the sort, as a forced generic plan. With a bound
field name instead of the literal, the forced generic plan of the sort falls
back to a sequential scan; the five-then-ten replay alone did not show it, so
the test does both. A range under a forced generic plan is not asserted: its
bound value is what a generic plan cannot see, and the name is not the cause.

Not measured: the 1,000,000-row case, and a published-only sort on a table with
many drafts (the second filter is not in the index).

## Test coverage over 80%

**Met.** The `Coverage (full suite)` job of CI run
[36945564023](https://github.com/The-Verscienta/kiln_cms/actions/runs/36945564023)
on `main` at `ac52b7fcb` (2026-10-02, the `v1.0.0-rc.3` merge) reports
**87.7%**: 39,710 of 45,270 relevant lines, over 1,050 files, merged from six
shards by `mix kiln.coverage.merge`. At the v0.12.0 merge (`1cc4d3c83`,
2026-09-27, run
[36356671129](https://github.com/The-Verscienta/kiln_cms/actions/runs/36356671129))
it was 87.1%.

That is 7.7 points over the plan's 80%, and 1.9 over the floor CI enforces:
`minimum_coverage` in `coveralls.json` is 85.8 (#1526), and the job fails
below it. The floor is set just under the measured number each time it moves,
so coverage cannot silently slide back under the metric.

## Zero-downtime releases

The plan's wording is "deployed and stable on Coolify with zero-downtime
releases". **This has not been shown.** Nobody has swapped one release for the
next while traffic was flowing and counted the failed requests. The pieces a
rolling deploy needs are present, including, since #1716, a rule that keeps
each migration compatible with the release before it. What is missing is the
demonstration.

**The maintainer accepted shipping 1.0 without it (decision 2026-10-02).**
The metric is recorded as missed, not as met.

### What exists

- **Migrations run on boot, safely in parallel.** The image's `CMD` is
  `bin/migrate && bin/server` ([`deploy.md`](deploy.md#what-happens-at-boot)).
  `Ecto.Migrator` takes a lock, so when several replicas start at once one
  migrates and the others wait. A new container serves nothing until its
  migrations are done.
- **Probes that separate "alive" from "ready".** `GET /live` (no database)
  for restart decisions, `GET /up` (database reachable) for routing decisions
  ([`deploy.md`](deploy.md), *Health endpoints*). A proxy that
  gates on `/up` does not send traffic to a replica that cannot serve it yet.
- **Graceful shutdown on `SIGTERM`, by default.** The release stops the
  application in order. Bandit's listener (Thousand Island) stops accepting
  and gives open connections up to 15 s (`shutdown_timeout`) to finish;
  Phoenix's socket drainer closes LiveView sockets in batches, so clients
  reconnect elsewhere; Oban gives running jobs 15 s
  (`shutdown_grace_period`). None of it is configured by Kiln, so these are
  the libraries' defaults.
- **A probe that waits for search** (#2166). `/live`, `/up` and `/ready`
  answer 503 until `KilnCMS.Search.Warmup` has run one search through the
  embedding and reranker servings, so a platform that swaps on "healthy"
  does not move traffic onto a node whose first searches would stall. And
  each search answers within `query_budget` (plus `cut_grace`, 100 ms by
  default, for a cut search's running sections to stop on their own since
  #2614), so one that arrives early anyway is bounded. Measured below, under [Search across a restart](#search-across-a-restart).
- **Multi-node correctness.** Cache purges reach every node (#1138),
  rate-limited auth buckets are counted cluster-wide, and Oban coordinates
  through Postgres. Two releases can run side by side.
- **Platform notes.** [`deploy-platforms.md`](deploy-platforms.md) already
  says that Render's disk turns zero-downtime deploys off (the old instance
  stops before the new one starts), and how to avoid it: use object storage.
- **Expand/contract migrations, enforced** (#1716). Every schema change
  keeps working with the release before it: add first, stop reading, drop
  in a later release ([`releasing.md`](releasing.md#migrations-expand-migrate-contract)).
  `mix kiln.migrations.check` runs on every pull request and fails one that
  adds a drop, rename, type change, `NOT NULL` tightening or blocking index
  build without a `kiln:contract-ok` marker naming the shipped release that
  stopped reading the old shape.
- **Upgrade rehearsal** (#1540, `scripts/upgrade_rehearsal/`) proves that
  a database written by an older release migrates forward and reads back. It
  does not run the old and new code at the same time.

`mix kiln.update` is not part of this picture. It moves a downstream
project's pin to a new upstream release. It says nothing about how the result
is deployed.

### What is missing

1. **A demonstration.** Two releases behind one proxy, a request loop running,
   the old one stopped with `SIGTERM` once the new one reports `/up`, and a
   count of non-2xx responses and connection errors. This was not done for
   #1546: the machine had no proxy (nginx, HAProxy, Caddy, Traefik) to put in
   front of them, and a hand-written proxy would test itself as much as Kiln.
2. **The production target does not roll.** Production for this repository
   is one Coolify container, redeployed by hand
   ([`deploy.md`](deploy.md#platform-notes)). Whether Coolify overlaps the old
   and new containers depends on its rolling-update prerequisites (a health
   check, no fixed container name, no host port binding), and nobody has
   written down which ones this deployment meets. Its health check is `/live`,
   so Coolify's gate is "serving HTTP", not "database reachable".
3. **The parts a schema rule cannot cover.** LiveView sessions reconnect,
   jobs past the grace period are rescued and re-run, and readiness does not
   flip before shutdown; [`releasing.md`](releasing.md#what-zero-downtime-does-and-does-not-cover)
   lists them. The expand/contract check also judges only the migrations a
   pull request adds: the history before #1716 is exempt, including
   `20260919191545_drop_webhook_plaintext_secret.exs`, which dropped a
   column in the same release that stopped reading it.

The smallest honest next step: run the demonstration above against two
consecutive release images, on Coolify or with Docker Compose and Traefik,
and record the error count here.

### Search across a restart

Measured on 2026-11-02 for #2166, after one production search took 27.6 s
around a deploy. One node is started cold, with semantic search and
reranking on the local Bumblebee servings (`KILN_ML=1`, `bge-small-en-v1.5`,
`bge-reranker-base`). From the moment the process is spawned, four clients
search `/api/search` in a loop and a fifth polls `/live` every 200 ms. The
corpus is 100 pages and 300 posts from `scripts/benchmarks/seed.exs`. "Before"
is the same build with the latch open from the start and `query_budget:
:infinity`, which is how a node behaved before #2166. "After" is the default.
Both ran back to back on a laptop with a load average of 9–17 from other
work (18 cores), so read the numbers as orders of magnitude.

| | Before | After |
|---|---|---|
| `/live` 503 window | none (200 as soon as HTTP was up) | 13.9 s, the warm-up (13.5 s in the log) |
| Slowest search, from the client | 10.7 s | 3.2 s |
| Steady state, p50 / p95, from the client | 8.3 s / 8.7 s | 1.9 s / 2.4 s |
| Searches answered in the run | 15 | 94 |
| Answered with `503` or `500` | 0 | 0 |
| Flagged `partial` | 0 | all 94 |

Every "after" search was partial. On this host one query embedding costs
about 315 ms idle, because the input is padded to the compiled batch shape
(`KilnCMS.Search.Serving`), and four clients plus a cross-encoder do not fit
in 1.5 s. So the semantic legs or the reranker were cut, and the response
said so. Kiln's own timing (`Server-Timing` `total`, and Phoenix's `Sent 200
in`) was 1.50–1.76 s on every request. The gap up to the client's 2–3 s is
the host: an empty `GET /live` took 0.2–0.9 s from the client under the
same load, against 0.09 s idle.

A first "after" run, before budgeted calls were capped by serving slots,
read 1.5 s inside Kiln but up to 10.8 s at the client. A rerank the budget
abandons still runs in the serving, and the backlog took the CPU. That is
why budgeted embeddings are capped (at one batch in this run, at
`embed_slots` since) and reranks at `rerank_slots`.

What this does not show: a swap between two containers behind a proxy, which
is the demonstration [above](#what-is-missing) still asks for. It shows the
half of it that belongs to one node. The node holds its health check at 503
until it can search at speed, and while it holds, searches that reach it
anyway are answered within the budget rather than queued. The roughly
fifteen minutes of origin `503` that Verscienta measured around the same
deploy are not reproduced here. Nothing in this run answered `503`, and that
window is still unexplained.

**The default path costs nothing.** With semantic search off, as a default
install runs, the budget is a deadline that never fires.
`scripts/benchmarks/api_latency.sh` with `BENCH_ENDPOINTS=search,search_common`
and `BENCH_CONCURRENCY=1,10`, run back to back on the #2166 branch and on
its base, had server p95s within 2 ms of each other in every row (load
average 5–9). Branch first, then base, in milliseconds:

| Endpoint | Cache | C | Branch p95 | Base p95 |
|---|---|---|---|---|
| search | cold | 1 | 17.1 | 17.3 |
| search | warm | 1 | 16.8 | 16.3 |
| search | cold | 10 | 19.2 | 18.9 |
| search | warm | 10 | 50.3 | 48.6 |
| search_common | cold | 1 | 23.7 | 23.8 |
| search_common | warm | 1 | 20.0 | 20.2 |
| search_common | cold | 10 | 64.5 | 64.4 |
| search_common | warm | 10 | 73.7 | 72.6 |

So the target row stands as it was: a rare word meets 50 ms from 10 clients
(just), and a common word does not, on either side.

Rerunning: `scripts/benchmarks/search_restart_boot.exs` boots the node and
says how to seed its database, and `scripts/benchmarks/search_restart.py`
drives it:

```bash
KILN_ML=1 MIX_ENV=dev mix compile
python3 -I scripts/benchmarks/search_restart.py before 30 4 "$PWD"
python3 -I scripts/benchmarks/search_restart.py after 30 4 "$PWD"
```

## Editor page-building and beta feedback

Both metrics are measured in the beta rounds, against a bar written down
before the first round ([`beta-testing.md`](beta-testing.md#the-v1-bar),
#1533): at least 80% of testers finish Scenario A in under 5 minutes, and at
least 5 non-technical authors across at least two rounds. NPS is reported but
is not a gate.

**Round 1** ran on 2026-09-26 and 2026-09-27, against the v0.11.0 image
([roll-up in #1534](https://github.com/The-Verscienta/kiln_cms/issues/1534)).
What it did and did not record:

- **Recorded:** findings, triaged by severity. The one S1 (#1683), the S2 and
  accessibility findings (#1671, #1673, #1674, #1676, #1677) and TOTP re-enrol
  (#1675) were fixed in v0.12.0, along with the security findings. The rest
  are P2 polish on the v1.0.0 milestone.
- **Not recorded:** any Scenario A timing, the number of testers, whether
  they were non-technical, and the NPS answers. So round 1 contributes nothing
  measurable to "an editor builds a page in under 5 minutes" or to "positive
  beta feedback", and it cannot count toward the five-author minimum.

**Round 2** (#59) ran against the published `v1.0.0-rc.2` image, a re-run
after some rc.1 sessions had used a local build
([roll-up in #59](https://github.com/The-Verscienta/kiln_cms/issues/59#issuecomment-5939367749)).
It met the v1 bar:

- **10 testers**: 1–5 technical, **6–10 non-technical authors**. With round 1
  unrecorded, round 2 alone supplied the five-author minimum.
- **Scenario A**: every tester finished in under 5 minutes, average **3:33**.
  That is 100% against the bar's 80%.
- **Rating**: mostly **B+, about 8/10**.
- **Findings**: 0 S1; the S2 findings (#1815, #1843, and #1833, found while
  fixing) were fixed before `v1.0.0-rc.3`, which carried every round-2 fix.
  An earlier batch run on v0.12.1 by mistake (#1800–#1806) was fixed but not
  counted toward the bar.

The same testers then checked `v1.0.0-rc.3` and found no issues.
