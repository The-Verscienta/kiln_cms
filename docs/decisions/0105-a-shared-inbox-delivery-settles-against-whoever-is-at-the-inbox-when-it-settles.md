# 0105. A shared-inbox delivery settles against whoever is at the inbox when it settles

- **Status** — accepted (2026-12-08), recording the choices that shipped with
  #2753 in 1.12.0.
- **References** — [#2753](https://github.com/The-Verscienta/kiln_cms/issues/2753)
  and [#3195](https://github.com/The-Verscienta/kiln_cms/pull/3195), one POST
  per inbox; [#3197](https://github.com/The-Verscienta/kiln_cms/issues/3197),
  which asked for this record; [#3401](https://github.com/The-Verscienta/kiln_cms/issues/3401)
  and [#3679](https://github.com/The-Verscienta/kiln_cms/pull/3679), which
  later gave each edit its own `Update` id (see "Since then" below).
  `KilnCMS.Federation.deliver_to_followers/5`, `KilnCMS.Federation.DeliveryWorker`,
  `Follower.delivery_inbox/1` and `Follower`'s `:at_inbox` read. The guide is
  [One POST per inbox](../federation.md#one-post-per-inbox-2753).
- **Changelog** — [1.12.0, Fixed](../changelog/v1.12.0.md#federation-shared-inbox-dedup).

## The problem

Before #3195, a publish wrote one ledger row and one `DeliveryWorker` job per
follower, each a signed POST to `Follower.delivery_inbox/1`: the follower's
`sharedInbox` when it has one. 2,000 followers on one instance were 2,000
identical POSTs to the same shared inbox per publish, which invites the
instance to rate-limit the site, and a `429` counts against every follower
toward `drop_follower_after`. The fan-out was not transactional either, so a
failure part-way made `AnnounceWorker` re-run it and re-send to everyone
already queued.

Grouping by inbox fixes the request count: everything the fan-out sends is
addressed to the public collection and the site's followers collection,
which is what a shared inbox fans out on, so one POST reaches every follower
behind it. But a delivery's outcome was each follower's own bookkeeping:
a success resets their failure count and stamps **Last delivered**, and an
exhausted failure charges them one failure and may drop them. With one row
for many followers, the row has to say whose bookkeeping its outcome lands
on, and the set of followers at that inbox can change while the job waits.

## Decision

- **One ledger row and one job per distinct inbox.** `deliver_to_followers/5`
  groups the deliverable followers by `Follower.delivery_inbox/1` (the shared
  inbox when it is set and not empty, otherwise the follower's own inbox).
- **A row's `follower_id` says whose outcome it is.** Set: exactly that
  follower. An inbox only one follower used when the row was written gets
  this, and so does every `Accept`. Empty: every follower whose deliveries go
  to the row's `inbox_uri` **when the delivery settles**, read through
  `Follower`'s `:at_inbox` (code interface `followers_at_inbox`), which is
  tenant-scoped and inherits `Follower`'s read policy.
- **Settle time, not write time.** A follower who arrived at that inbox
  after the row was written is credited or charged too; it is the same
  endpoint, and the one POST reached them as much as anyone. A follower
  dropped since the row was written matches nothing, and neither does one
  whose deliveries now go to another inbox.
- **Settling is one atomic bulk `UPDATE`.** A success resets everyone the
  row covers and an exhausted failure adds one failure to each of them
  (`:record_success` and `:record_failure` are atomic), then drops those it
  takes to the ceiling. Each follower is still charged once per exhausted
  delivery, so a dead instance's followers are dropped after the same number
  of publishes as before.
- **The fan-out is all or nothing.** The ledger rows and the jobs
  (`Oban.insert_all`, in chunks of 500) are written in one
  `Repo.transaction`. A failure part-way rolls both back and the calling
  worker (`AnnounceWorker`, `ActorUpdateWorker`) retries from a clean start.
  An `Accept`'s row and job are written in one transaction the same way.

## Rejected

- **Unique Oban jobs on `{org, document, activity_type, inbox}`**, which
  #2753 suggested, to keep a retried fan-out from queueing a second
  delivery:
  - A key without the activity in it would deduplicate a second, legitimate
    `Update` to an inbox whose first one is still queued. `DeliveryWorker`
    retries up to 12 times with a backoff that doubles from a minute to a
    6-hour cap, so a delivery to a slow instance stays `:retryable` for most
    of a day. The edit made in that time would be dropped, and the instance
    would keep the stale version. When #3195 was written, document activity
    ids were also reused across edits, so even a key on the activity id had
    the same flaw.
  - A deduplicated job would leave its ledger row `:pending` until the
    30-day prune.
  - Oban's Basic engine (2.24) ignores `unique` in `insert_all`, which the
    chunked fan-out uses.
- **A ledger identity** (a unique index on the delivery rows) has the same
  flaw as the unique key, permanently rather than for a job's lifetime, and
  would need a migration.

## Deferred

The transaction leaves one window: a worker that dies after the commit and
before Oban records its job done fans out again on retry, one extra POST per
inbox. Closing it needs a `fanout_key` on the ledger rows and a unique index
on it, which on a large `federation_deliveries` table has to be built
concurrently, outside the migration transaction. #3195 left that for later
and documented the window instead: a duplicate costs one request per inbox,
and for a document activity it carries an id the receiver has already seen.

## Consequences

- **Recent deliveries** on `/editor/federation` shows one row per inbox,
  not one per follower, and says so under the table (#3197). The
  **Followers** table's **Last delivered** and **Failures** columns are
  where the per-follower outcome still shows.
- Matching a shared row to its followers reads the site's followers by
  inbox on every settle; there is no index on the shared inbox column yet
  ([#3187](https://github.com/The-Verscienta/kiln_cms/issues/3187)).
- Rolling back to a release before #3195 leaves shared rows still queued
  that the old worker credits to nobody.

## Since then

#3679 (for #3401) gave each edit its own `Update` activity id, built from
the document and its `updated_at`, so the "activity ids are reused across
edits" half of the first rejection no longer holds for a key that includes
the id. The other reasons still do: the key #2753 proposed has no activity
id in it, a deduplicated job still strands its ledger row, and Basic's
`insert_all` still ignores `unique`. The deferred window is unchanged: a
re-run fan-out of an edit still carries that edit's `Update` id, because the
id is built from the record rather than minted per run, and an actor
`Update` from a re-key still gets a fresh id on each run.

#3187 (2026-12-11) indexed the settle's read: `federation_followers` has
`(org_id, shared_inbox_uri)` and `(org_id, inbox_uri)`, one per arm of
`:at_inbox`'s `OR`, so matching a shared row to its followers no longer scans
the org's followers. The consequence above about the missing index no longer
holds.

#3186 (2026-12-11) sends every `Accept` to the follower's personal inbox
rather than its shared one, since it is addressed to that actor alone. It
still carries `follower_id`, so its outcome lands on that follower only, as
above.
