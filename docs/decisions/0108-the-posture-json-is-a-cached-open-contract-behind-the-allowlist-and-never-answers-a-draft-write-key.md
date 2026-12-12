# 0108. The posture JSON is a cached, open contract behind the allowlist, and never answers a draft-write key

- **Status** — accepted (2026-12-11), recording the choices that shipped with
  `GET /api/security/posture` (#2521) in 1.9.0.
- **References** — [#2521](https://github.com/The-Verscienta/kiln_cms/issues/2521)
  and [#2648](https://github.com/The-Verscienta/kiln_cms/pull/2648), the
  endpoint; [#2645](https://github.com/The-Verscienta/kiln_cms/issues/2645),
  which asked for this record. `KilnCMSWeb.SecurityPostureController`,
  `KilnCMSWeb.SecurityPostureJSON`, `KilnCMS.Security.Posture.snapshot/2`,
  `KilnCMS.Cache.security_posture_key/2`, the
  `KilnCMS.Security.PostureReport` `:snapshot` action and its policy, and the
  router's `/api/security` scope. The guide is
  [Security posture (monitoring)](../api.md#security-posture-monitoring).
  [ADR 0107](0107-a-posture-check-reads-the-enforcing-resolver-and-a-plugin-check-runs-with-no-actor-under-a-deadline.md)
  records how the checks themselves are run.
- **Changelog** — [1.9.0, Added](../changelog/v1.9.0.md#security-posture-json).

## The problem

The Security posture page is only read when someone opens it. A monitor
should be able to poll the same checks and alert when a line turns **Fix
now**. That puts the report on the API, where four questions each have an
obvious answer that a later change will be tempted to take:

1. Every poll runs every check, each in its own task. Should a poll run them?
2. Who may call it? Any key that can read the site's content, or only some?
3. Where does the admin allowlist sit relative to the credential check?
4. What may a consumer rely on, and what may Kiln change?

## The decision

### A snapshot, cached for 30 seconds per node, without details

`KilnCMS.Security.Posture.snapshot/2` runs the report in English, empties
every result's `details` (they name people and keys), and keeps it in this
node's cache for 30 seconds under
`KilnCMS.Cache.security_posture_key/2`: the site and the sorted scope set.
Concurrent misses for one key wait on a single run. A burst of monitors runs
the checks at most once per window per node, and `generated_at` says how old
the answer is. Keying on the scope set means a site administrator is never
served the `:deployment` lines a platform administrator's call left in the
cache. Details are stripped *before* caching, so no cached copy holds them.
A busy answer (the site's three report slots full) is a `503` with
`retry-after: 5` and is never cached.

### A `draft_write` key is refused, whoever owns it

The `:snapshot` policy `forbid_if KilnCMS.Accounts.Checks.DraftWriteKey`
before it authorizes a site administrator, so a drafts-only key is `403`
`forbidden` even after its owner becomes an administrator. A key minted to
draft content must not become a key that reads the site's security posture
because its owner was promoted. The page's `:run` action carries the same
`forbid_if`.

### The admin allowlist runs before authentication

The route pipes through `:admin_allowlist_api` first, then `:no_store`,
then `:api` (rate limit, bearer, API key). An off-list caller gets `403`
`network_not_allowed` (or `503` when the list cannot be read) whatever its
credential, so it learns nothing about whether its key is valid, and a
stolen key is useless from outside the listed networks.

### The response is an open, additive contract

`version` changes only for a change that breaks the rules below.

- Fields are added, never removed, renamed or retyped.
- Value sets are open: `status`, `checks[].status`, `source`, `scope` and
  `error` may gain a value, and `counts` may gain a key. A consumer reads an
  unknown status as a warning.
- Core check ids (`core.…`) and the keys of core checks' `facts` are
  contract; a plugin's ids and facts are the plugin's own.
- `title` and `summary` are English prose that may be reworded; the order of
  `checks` is not contract.
- The `:api` pipeline accepts JSON only: an `Accept` that names neither JSON
  nor a wildcard is `406`, after the allowlist and before the rate
  limit (#2645).

## What was rejected

- **Running the checks on every poll.** Each run starts one task per check;
  a handful of monitors every few seconds would fill the posture task
  supervisor and starve the page.
- **Caching per actor.** Two administrators of one site see the same lines;
  keying on the scope set gives the same isolation with one run per window.
- **Keeping details in the cache and stripping them on the way out.** The
  cache would then hold email addresses and key names for 30 seconds on
  every node, for a response that never shows them.
- **Allowing any key that reads the site.** A `:read` key held by an editor
  would expose which security settings are off.
- **Authenticating first, then checking the allowlist.** An off-list caller
  could then tell a valid key from an invalid one by the status code.
- **A closed schema with `enum`s.** Every new status or check would be a
  breaking change for a consumer that validated against it, and the
  OpenAPI document (`getSecurityPosture`) deliberately carries no `enum`.
