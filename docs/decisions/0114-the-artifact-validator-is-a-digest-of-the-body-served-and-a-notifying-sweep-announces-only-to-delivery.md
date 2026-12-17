# 0114. The artifact validator is a digest of the body served, and a notifying sweep announces only to delivery

- **Status** — accepted (2026-12-17). Records the design of #2463 / PR #2583
  and the follow-ups of #2584. See also
  [ADR 0060](0060-an-artifact-change-bumps-format-version-only-when-every-existing-document-needs-it.md),
  whose "cost of a bump" this changes for `/api/sync` mirrors.
- **References** — [#2463](https://github.com/The-Verscienta/kiln_cms/issues/2463)
  (re-renders never reached clients that revalidate);
  [#2583](https://github.com/The-Verscienta/kiln_cms/pull/2583) (the body
  digest, the build fingerprint and `mix kiln.refire_all --notify`);
  [#2584](https://github.com/The-Verscienta/kiln_cms/issues/2584) (`/api/sync`
  sees re-fires, `--org`/`--site`, one purge per site at the end of a sweep,
  the feed's `reason`, redelivering after an auto-disable);
  [#2048](https://github.com/The-Verscienta/kiln_cms/issues/2048)
  (`Firing.refire/3`).
- **Changelog** — the Unreleased section of [CHANGELOG.md](../../CHANGELOG.md).

## The problem

A **re-render** changes what Kiln serves without an edit. An upgrade changes
what firing produces and `mix kiln.refire_all` re-fires every published
document; a fragment, a type's custom fields or its SEO pattern changes and
the documents that use it re-fire. The artifact is rewritten. Nothing about
the document moves: no version row, no `updated_at`, no `published_at`.

Before #2583 every channel a consumer had keyed on something that does not
move:

- The artifact API's `ETag` was built from `updated_at`
  (`ArtifactController`), so a client holding the old body was answered
  `304` for ever.
- Kiln's own HTML `ETag` hashed the content columns and the head generation,
  with no build input, so a deploy that changed markup answered `304` too.
- The sweep was silent: no webhook, no change-feed event, no purge.
- `/api/sync` reads its deltas from the version tables, so a mirror never
  heard of a re-render.

## Decision 1: the validator is a digest of the bytes served

The artifact `ETag` is `W/"<id>-<locale>-<surface>-b<digest>[-<variant>]"`,
where the digest is taken over the body actually served: the stored JSON on
the plain path, the projected map for `?fields=` and `?expand=`, the Markdown
for `llm`. `Firing.Cache.put/5` stores bodies after a JSON round trip so a
body cached at fire time and one read back from the table digest alike.
`Last-Modified` stays the edit time.

So the validator moves **exactly when the bytes do**: a re-render that
changed the body is a `200`, and a re-fire that produced the same body (a
no-op republish, a sweep after a release that changed nothing for this
document) keeps its `ETag` and stays a `304`.

Rejected:

- **`updated_at`** (the old form): does not move on a re-render. That was the
  bug.
- **A build version or build fingerprint in the artifact `ETag`.** It would
  move every artifact's validator on every deploy, whether or not its body
  changed, and every client would refetch the whole corpus. It would also
  miss what is not a deploy: a fragment edit re-fires the documents that
  embed it on the same build. The HTML `ETag` does carry a build fingerprint
  (`KilnCMSWeb.BuildFingerprint`), because a page is rendered per request
  from templates the build owns; there is no stored body to digest.
- **`format_version` in the `ETag`.** It moves only when every existing
  document needs it ([ADR 0060](0060-an-artifact-change-bumps-format-version-only-when-every-existing-document-needs-it.md)),
  and most artifact changes are additive and leave it alone.
- **`fired_at`.** Moves on every fire, so a no-op re-fire would invalidate
  every cache it touched.

The cost: computing the digest needs the body, so a conditional request reads
it. The plain path serves the JSON the cache already holds, so a `304` does
not re-encode.

## Decision 2: a notifying sweep announces to delivery only

`mix kiln.refire_all --notify` (`Sweep.run(notify: true)`) sends each re-fired
published document as `<type>.updated` with `"reason": "refire"` to the
**webhook endpoints and the change feed**, and to nothing else
(`Webhooks.dispatch/4`'s `announce: :delivery`). Those are the consumers that
hold a copy of the body and need to refetch it.

Not to:

- **Automation.** Every "on updated" rule would run once per published
  document. A re-render is not an edit, and a rule written for edits is not
  written for that.
- **Federation.** The site's followers would be sent the whole site at once.
- **IndexNow.** Every URL would be submitted, for pages whose content did not
  change.
- **A CDN purge per document.** A purge is per site (one surrogate key), so a
  purge per fire would empty the site's cache about every two seconds for the
  length of the sweep. Instead (#2584) each site gets **one** purge once its
  sweep fires have finished (`KilnCMS.Firing.SweepPurgeWorker`), waiting at
  most a configured time.

The sweep's jobs carry `"announce" => "delivery"`, never `"refire" => true`.
`Firing.refire/3` (#2048) dedupes pending jobs on `"refire"`: a sweep job
marked that way would swallow an overlay's requested re-fire, and with it the
full announcement (purge, automation, federation) that re-fire owes. A
requested re-fire keeps its full announcement and is marked
`reason: "refire"` too.

A silent sweep (the default, and `sweep_type/2` for an SEO pattern change)
stays silent. Its consumers converge by revalidating (Decision 1) or by
reading `/api/sync`.

Rejected:

- **The full announcement.** For the reasons in the list above.
- **No announcement, ever.** A consumer that caches on webhooks rather than
  revalidating would never learn the body changed.
- **A new event name** (`<type>.rerendered`). Every receiver would have to
  learn it before getting any benefit. An `updated` with a `reason` is
  something an existing receiver already handles by refetching.

## Decision 3: the other channels follow from it (#2584)

- **`/api/sync`** reads a second delta source: documents whose `:json`
  artifact was fired in the window (`published_artifacts.fired_at`, through a
  covering partial index). Each is classified by current state like a
  versioned one, so this source only adds an upsert of a public document or a
  tombstone of one disclosed before. A pending document whose fire lands may
  be reported once more in the next delta; upserts are idempotent.
  `GET /api/feed`'s resume replay leaves this source out (`refires: false`):
  the live stream never carried a silent re-fire, and replaying an upgrade
  sweep would put any site larger than the replay limit past it on every
  deploy.
- **The change feed** carries the payload's `reason` on the event and in the
  SSE `data:` only when it is `"refire"`; an edit's frame is byte-identical
  to before.
- **Redelivery after an auto-disable.** A notifying sweep can trip
  `auto_disable_after` on a receiver that answers `429`. An admin can send an
  endpoint's failed deliveries since a time again
  (`WebhookDelivery :redeliver_failed`, `KilnCMS.Webhooks.Redelivery`):
  bounded, stamped so a row is never sent twice, and leaving out a row that a
  later delivery of the same document supersedes. Events dispatched while the
  endpoint was disabled have no row; re-announcing the site
  (`--notify --org`) or `/api/sync` recovers those.
