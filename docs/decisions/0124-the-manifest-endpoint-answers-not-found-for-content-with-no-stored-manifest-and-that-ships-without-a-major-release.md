# 0124. The manifest endpoint answers "not found" for content with no stored manifest, and that ships without a major release

- **Status**: accepted (2026-12-28)
- **References**: [ADR 0084](0084-a-minor-release-may-tighten-a-documented-write-when-the-old-input-corrupted-data-or-bypassed-review.md)
  (the other exception to the stability promise, for refused writes);
  [Signed content provenance](../provenance.md).
- **Changelog**: the release this ships in, under Breaking and Upgrade notes in
  [CHANGELOG.md](../../CHANGELOG.md).

## The problem

`GET /api/provenance/:type/:slug` is a **Covered** surface, and so is every
documented answer under it. Until now it made and signed a manifest during the
request when the artifact had none stored, and
`GET /api/provenance/:type/:slug/verify` always checked a manifest made during
the request.

A manifest is Kiln's statement about what was fired. One that is made while a
request is answered is only a statement about what is stored at that moment, and
its reader can't tell the two apart. So Kiln now signs an artifact only while it
fires it, from the document (`KilnCMS.Provenance.sign_fired/4`).

That changes documented answers. The [API guide](../api.md) ("Versioning &
stability") would put such a change under an `/api/v1/…` prefix and keep the old
paths for at least two minor releases and six months. ADR 0084 doesn't help: it
covers input that a write refuses, and names a reshaped response as something
that still needs a major release.

## Decision

The change ships in a minor or patch release, on the existing paths, as a
**security exception** to the stability promise.

| Request | Before | After |
|---|---|---|
| `GET /api/provenance/:type/:slug`, no stored manifest | `200` with a manifest made for the request, or `503` when no key resolved | `404` with the code `unsigned` |
| `GET /api/provenance/:type/:slug/verify` | A verdict on a manifest made for the request, or `503` when no key resolved | A verdict on the stored manifest; `"verified": false` when there is none. Never `503` |

What stays the same:

- the paths, and the shape of a manifest;
- the answer for content whose manifest is stored;
- the fields of the `/verify` body;
- `GET /api/provenance/verify/:type/:slug`, which already judged the stored
  manifest and already had `unsigned` as an answer.

The release that carries it must:

- list both endpoints under **Breaking** in `CHANGELOG.md`, with the answers
  before and after;
- say under Upgrade notes that content with no stored manifest has to be
  [fired again](../provenance.md#content-with-no-manifest), once every node
  runs the new release.

A rollback is safe for the data: the older release reads the same rows. It also
goes back to signing on request.

**This is not a general permission.** It covers these two answers. Another
covered answer that has to change for security needs its own decision, by the
project's owner, with its own record.

## Rejected

- **Hold it until 2.0.** Until then, Kiln would go on signing what it can't
  vouch for.
- **Put the new answer under `/api/v1/…` and keep the old paths.** The old paths
  would be the ones that keep signing on request.
- **Keep the old answer behind a setting.** One node with the setting on is
  enough to undo the change for the whole site, because every node signs with
  the same key.
- **Sign on request, and mark the manifest as made on request.** Verifiers that
  exist today check the hash and the signature, and would ignore the mark.
- **Sign the stored artifacts once, while upgrading.** That signs whatever is
  stored, too. Firing again makes each artifact from its document.
