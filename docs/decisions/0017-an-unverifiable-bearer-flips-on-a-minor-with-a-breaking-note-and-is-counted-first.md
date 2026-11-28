# 0017. An unverifiable bearer flips on in a minor, under Breaking, and is counted first

- **Status** — accepted (2026-11-07). Refines the "#2161 commitment" in
  [ADR 0012](0012-headless-services-get-a-draft-write-api-key-scope-not-oidc-pass-through.md).
  The default has already flipped (it ships on); this records why that is a
  minor and what was added so operators can see it coming. Amended 2026-11-10
  by [#2318](https://github.com/The-Verscienta/kiln_cms/issues/2318) (the
  escape hatch's removal is gated on the count), 2026-11-13 by
  [#2634](https://github.com/The-Verscienta/kiln_cms/issues/2634) (the GraphQL
  socket refuses too) and 2026-11-13 by
  [#2635](https://github.com/The-Verscienta/kiln_cms/issues/2635) (the count is
  exported), 2026-11-20 by
  [#2632](https://github.com/The-Verscienta/kiln_cms/issues/2632) (any case of
  the scheme) and 2026-11-28 by
  [#2870](https://github.com/The-Verscienta/kiln_cms/issues/2870) (the bridge
  socket refuses too); see the "Amendment" sections.
- **References** — [#2161](https://github.com/The-Verscienta/kiln_cms/issues/2161),
  [#2273](https://github.com/The-Verscienta/kiln_cms/issues/2273).
- **Changelog** — the Unreleased section of [CHANGELOG.md](../../CHANGELOG.md).

## The problem

A `Bearer` JWT that does not verify used to be served as anonymous: a `200` with
published content, so the client never learned it was signed out. ADR 0012
committed to a `401`, behind a flag in one release and on by default in the
next. Two questions that record left open:

1. **Is flipping a default that turns a `200` into a `401` a major?** No.
   `docs/releasing.md` defines major as "the overlay contract broke" and files a
   flipped default or a changed status code under `### Breaking` in a **minor**.
   The 1.x additive-only habit for public wire behaviour is why this needs a
   Breaking note and an announced release before it, not a different number.
   A major would train operators to pass `--allow-major` for a change that
   breaks no overlay.
2. **Who actually breaks?** Not an attacker: a well-meaning client that attaches
   a stored token to every call, including calls to public content (a static-site
   build, a server-side fetcher, a mobile app). It used to get published content
   and now gets a `401`. Verscienta's sites are production consumers and may do
   this.

## Decision

- The flip stays in a **minor**, as `### Breaking`, with the release note below.
- Every stale-bearer request emits `[:kiln_cms, :api, :invalid_bearer]` whether
  or not it is refused, with `enforced`, `surface`, `read?` and `reason`
  (`expired` / `malformed` / `invalid`) and no token, user or address. `read?`
  (a `GET`/`HEAD`, or anything on `/gql`) is the proxy for "a public route that
  never needed the token"; whether a route is public is a policy question the
  plug cannot answer. This lets an operator count the callers a release would
  break, and the same data says how many are still sending a stale token while
  the one-release escape hatch (`KILN_API_REJECT_INVALID_BEARER=false`) is open.
- The check covers only pipelines that load a JWT (`/api/*`, `/gql`). Public
  HTML, `/preview`, `/api/auth/*` and `/api/openapi` still ignore a stale token,
  so this is not "all bearer tokens are validated". `kiln_…` API keys already
  returned `401` when invalid.

## Considered and rejected

- **A response header (`x-kiln-token-status`) while the flag is off.** It helps
  only during the one release the flag is off, and the default is now on.
- **Gating the flip on a telemetry threshold.** Written and reconsidered: the
  flag shipped a release ahead of the flip, as 0012 specified, and the escape
  hatch covers a client that cannot be fixed in time. A threshold nobody was
  collecting for would have been a gate in name only.
- **Never flip**, **a major**, **a per-organisation setting**: the first
  contradicts 0012, the second misreads `releasing.md`, the third needs a
  migration for a behaviour no tenant asked to vary.

## Interaction with #2273

Headless services use `kiln_…` keys (ADR 0012), which already `401` when
invalid, so the lenient path left was the user-JWT one: a human or browser
credential. 0012 names the hazard for a draft-write key: a typo in the secret
should not read as a successful public request. Had #2273 gone the OIDC route,
a failing external-issuer JWT would have hit this same path; it did not, so the
two decisions are separable.

## Release-note wording

> **Breaking: a bearer token that does not verify now returns `401`.**
> `/api/*` and `/gql` used to treat an expired, revoked or malformed
> `Authorization: Bearer` JWT as an anonymous request and return the published
> content. They now return `401 invalid_token`. A client that attaches a stored
> token to every request, including requests for public content, will start
> failing once the token expires: drop the header, or sign in again, on a `401`.
> API keys (`kiln_…`) are unchanged. Count affected requests with the
> `[:kiln_cms, :api, :invalid_bearer]` telemetry event. To buy time set
> `KILN_API_REJECT_INVALID_BEARER=false`; the variable is removed in the next
> release.

## Amendment (2026-11-10): the escape hatch's removal is gated on the count

[#2318](https://github.com/The-Verscienta/kiln_cms/issues/2318). The reasoning
above rejects gating the *flip* on a telemetry threshold. It does not cover
removing `KILN_API_REJECT_INVALID_BEARER`, which has not happened, and that
removal is gated:

- **Signal.** `[:kiln_cms, :api, :invalid_bearer]` events with `enforced: false`
  and `read?: true`: stale tokens still reaching public reads while the hatch is
  open. (Only an operator who set the variable to `false` produces
  `enforced: false`, so the count is read on the instances that use the hatch.)
- **Who reads it.** kilncms.dev and the Verscienta sites (production consumers)
  report the count before the release that removes the variable.
- **Fallback.** If the count is not zero when the removal release arrives, the
  hatch stays one more release, and this record is amended again; the same check
  is repeated before the release after. The telemetry only informs the
  release-note wording if removal is eventually forced.

Read `enforced: true` alongside it: those are the `401`s actually served, which
say whether removal hurts anyone. `enforced: false` alone is zero by
construction on an instance that never set the hatch, so zero there is not
evidence about stale clients elsewhere. Core attaches no handler or metric to
the event; the reporting sites attach their own (`:telemetry.attach/4`).

The `/gql` `401` body (#2318) is now GraphQL-shaped and keeps `code:
"invalid_token"` beside `extensions.code: "unauthenticated"`, so a client that
read the old envelope's `code` still matches; the case-insensitive scheme match
also turns a `bearer <jwt>` that used to be served as anonymous into a `401`.
Both go under Breaking in the release note. (Superseded for a *valid* JWT by
the 2026-11-20 amendment below: `bearer <jwt>` now authenticates.)

This changes the "removed in the next release" wording in the release note
above and in ADR 0012's table: removal is *planned* for the next release and
happens only when the count is zero.

## Amendment (2026-11-13): the GraphQL socket refuses too, and MCP is key-only

[#2634](https://github.com/The-Verscienta/kiln_cms/issues/2634). The decision
above covered only the pipelines that run `KilnCMSWeb.Plugs.ApiKeyAuth`
(`/api/*`, `/gql`). Two surfaces sit outside it, and each was checked:

- **`/ws/gql` now refuses a connect whose bearer does not verify.** The socket
  takes a JWT as its `token` connect param (or `Authorization: "Bearer …"`),
  and one that failed verification (expired, revoked, garbled) used to connect
  as anonymous: the same silent downgrade this record removed over HTTP. So
  did a `kiln_` API key, which the socket has never verified. `connect/3`
  now answers `:error` for all of them, and Phoenix answers the handshake
  `403`. No token still connects anonymously. It follows the HTTP rule in
  every respect: the same `KILN_API_REJECT_INVALID_BEARER=false` escape hatch
  restores the anonymous connect, and every such connect emits
  `[:kiln_cms, :api, :invalid_bearer]` (`surface: :graphql`, `read?: true`),
  so the count that gates the hatch's removal includes it.
- **`/mcp` needs no change.** It accepts API keys only
  (`AshAuthentication.Strategy.ApiKey.Plug`, `required?: true`), so a JWT, a
  stale or expired one, or garbage is a `401` already, and is now pinned by a
  test. It never had an anonymous fallback to remove.

Consistency won over leaving the socket lenient, for the reason the record
gives: a client with a broken credential should learn it rather than read
public content as if signed in. It goes under **Breaking** in the release
note, as the HTTP flip did, because a client that connected with a stale
token, or that passed an API key to the socket, used to get published content
and now gets no socket:

> **Breaking: `/ws/gql` refuses a token that does not verify.** A GraphQL
> websocket connect whose `token` param is an expired, revoked or malformed
> JWT, or a `kiln_` API key (which this socket never accepted), used to
> connect as anonymous. It is now refused (`403` at the handshake). Connect
> with no token to read as the public, or sign in again; use `POST /gql` with
> an API key. `KILN_API_REJECT_INVALID_BEARER=false` restores the old
> behavior for now.

`/ws/bridge` was outside #2634 and was left unchanged then: it takes no JWT,
refuses a bad `preview_token`, and connected an `api_key` that did not verify
as anonymous (published-only). The 2026-11-28 amendment below supersedes this
paragraph.

## Amendment (2026-11-13): the count is exported (#2635)

[#2635](https://github.com/The-Verscienta/kiln_cms/issues/2635). This
supersedes the 2026-11-10 amendment's "Core attaches no handler or metric to
the event": `KilnCMSWeb.Telemetry.metrics/0` now counts it, so the reporting
sites need no handler of their own.

- **Metric.** `kiln_cms_api_invalid_bearer_count` in the Prometheus exporter,
  labeled `enforced`, `surface`, `read` and `reason`. `read` is the event's
  `read?`, renamed because a `?` is not valid in a Prometheus label name; the
  event itself is unchanged. No token, user or address is a label.
- **Query.** The signal the removal is gated on is whether any
  `enforced="false", read="true"` series exists in the release window:
  `max_over_time(kiln_cms_api_invalid_bearer_count{enforced="false",read="true"}[<release window>]) > 0`,
  with `enforced="true"` beside it, as above. Not `increase()`: a series is
  created by its first event and first scraped at `1`, so `increase()` misses
  the first event of every label set after a restart.
- **Limits.** The count exists only where the exporter is on
  (`KILN_METRICS_ENABLED`), which is off by default, so each reporting site
  turns it on and scrapes it. The counter is in memory and starts again from
  zero when the node restarts, so a deploy inside the window drops whatever
  was counted after its last scrape.

See [observability.md](../observability.md#refused-api-credentials).

## Amendment (2026-11-20): a valid JWT under any case of the scheme authenticates (#2632)

[#2632](https://github.com/The-Verscienta/kiln_cms/issues/2632). This
supersedes the 2026-11-10 amendment's sentence that the case-insensitive
scheme match turns `bearer <jwt>` into a `401`. That `401` came from
AshAuthentication's JWT loader reading only the exact `Bearer ` spelling, not
from this record's rule: a valid token is not a token that fails to verify.
`KilnCMSWeb.Plugs.LoadFromBearer` now loads the user under any case of the
scheme on `/api/*`, `/gql` and `/api/feed`, so `bearer <jwt>` and
`BEARER <jwt>` authenticate. Everything this record refuses is still refused
in any case: a token that does not verify, and a bare `Bearer`.

Two surfaces outside `KilnCMSWeb.Plugs.ApiKeyAuth` follow:

- **`/ws/gql`** reads an `authorization` connect param under the scheme in any
  case. A lowercase valid JWT connects as its user; lowercase garbage and a
  bare `Bearer`, which the socket used to ignore and connect anonymously, are
  refused like any token that does not verify, under the same
  `KILN_API_REJECT_INVALID_BEARER` escape hatch and telemetry. This goes under
  **Breaking**, for the reason the 2026-11-13 amendment gives.
- **`/mcp`** now authenticates with `KilnCMSWeb.Plugs.RequireApiKey` rather
  than `AshAuthentication.Strategy.ApiKey.Plug` directly. It is still
  key-only, and a JWT, garbage or a bare `Bearer` is still a `401`; a `kiln_`
  key under a lowercase scheme or in a later `Authorization` value now
  authenticates, as on `/api`.

## Amendment (2026-11-28): the bridge socket refuses a key that does not authenticate (#2870)

[#2870](https://github.com/The-Verscienta/kiln_cms/issues/2870). This
supersedes the 2026-11-13 amendment's paragraph that `/ws/bridge` still
connects an `api_key` that does not verify as anonymous. The visual-editing
bridge socket now refuses such a connect (`:error`, a `403` handshake), for
the reason this record gives: a front end holding a dead credential should
learn it, not quietly watch only what is public. The same key was already a
`401` on HTTP, including the bridge's own annotated read
(`GET /api/visual-editing/:type/:slug`), so the socket's leniency served no
client that otherwise worked.

The rule splits on what the `api_key` is, to match HTTP rather than this
record's flag alone:

- **A `kiln_` key that does not authenticate is refused always,** whatever
  `KILN_API_REJECT_INVALID_BEARER` says, and emits no `invalid_bearer` event.
  That covers an unknown, revoked or expired key, an erased owner's key, a key
  whose scope this release does not know, and a key the CMS could not check
  (`KilnCMS.Accounts.actor_from_api_key/1` answers `:error` for all of them,
  including on a database error). `KilnCMSWeb.Plugs.ApiKeyAuth` refuses the
  same key on `/api/*` without consulting the flag and without counting it;
  the flag is the escape hatch for stale user JWTs, not for keys, and a socket
  that honored it for keys would be more lenient than HTTP.
- **Any other value is the stale-bearer case** this record governs: a JWT
  (which the bridge has never accepted, so a valid one counts too), garbage,
  an empty string, a non-string such as `api_key[]=…`. It is counted on
  `[:kiln_cms, :api, :invalid_bearer]` with `surface: :bridge` and
  `read?: true` (every bridge connect is a read), and refused unless
  `KILN_API_REJECT_INVALID_BEARER=false`, under which it connects as
  anonymous.

As with `/ws/gql` under #2634, the non-`kiln_` path is enforced in the same
release that starts counting it, not counted for a release first. The
precedent's reasoning holds: the HTTP default had already flipped and been
counted, the socket only stopped being the exception, and the same flag is
its escape hatch, on the same terms. The bridge series joins the count
that gates the flag's removal; a `kiln_` key is outside that count and has no
escape hatch, because HTTP never gave it one.

A string `preview_token` is still the only credential consulted when it is
present; a non-string one (`preview_token[]=…`) is now refused rather than
skipped. No `api_key` still connects as anonymous. `bridge.js` logs one
console warning when it gives up reconnecting, since a refused `kiln_` key
leaves nothing in the server's metrics. This goes under **Breaking**:

> **Breaking: `/ws/bridge` refuses an `api_key` that does not authenticate.**
> A visual-editing bridge connect whose `api_key` is revoked, expired or
> otherwise dead used to connect as anonymous and receive published-document
> updates. A dead `kiln_` key is now refused always; any other value is
> refused unless `KILN_API_REJECT_INVALID_BEARER=false`. Replace or remove the
> key, or give the bridge a preview token.
