# KilnCMS Unreleased — full release notes

The long-form entries behind the Unreleased section of
[CHANGELOG.md](../../CHANGELOG.md), as they were written when each change
merged. `CHANGELOG.md` carries the one-line summary of each; this file
carries the reasoning.

## Changed

<a id="second-factor-sign-in-log"></a>

- **The security log records which second factor a sign-in dealt with (#2826).** A `sign_in` or `sign_in_failed` event at the second-factor prompt now carries a `second_factor` metadata key, and the [Security log](../security-events.md) page shows it as a sub-line under the event — "Authenticator app", "Passkey" or "Recovery code". Before this, every refused second factor recorded the same opaque `method="second_factor"`, `reason="invalid_code"`, so a reviewer could not tell a mistyped authenticator code from a failed passkey step-up, and a successful sign-in recorded only its first factor.
  - **On a success (`sign_in`).** The value is exact, taken from the verified account: `totp` for an authenticator code, `recovery` for a spent recovery code (which also writes its own `recovery_code_used` event), `passkey` for a passkey step-up. A one-factor sign-in carries no such metadata, so the key is absent and the event shape is unchanged.
  - **On a refusal (`sign_in_failed`).** The value names the channel the refused step came through, not the factor the person meant to use: `totp` for the code form and `passkey` for the step-up. The code form is a single field that takes either an authenticator code or a recovery code, so a wrong recovery code is honestly recorded as `totp` — the two cannot be told apart at the prompt. The key is absent on a `sign_in_failed` that was not at the second-factor prompt (a wrong password, a human-verification refusal, a breached password at sign-in).
  - **What did not change.** No migration: `second_factor` is a new allowlisted key on the existing event `metadata` map, which names no person. The CSV export columns are unchanged — metadata has never been in the export — and no JSON:API or GraphQL surface exposes these events, so there is no API change. Rolling the pin back is safe; an older node simply stops recording the key.

<a id="headless-sign-in-error-locale"></a>

- **Headless sign-in error detail strings are localizable (part of #3506).** The human-readable `detail` (and `message`) strings returned by `POST /api/auth/sign_in` and `POST /api/auth/sign_in/verify` — "Invalid email or password", "That code isn't valid", "Too many attempts. Try again later." and the rest — now go through gettext, with Spanish and French translations shipped. The machine-readable `code` values (`invalid_credentials`, `invalid_code`, `pending_expired`, `too_many_attempts`, `second_factor_required`, `password_reset_required`, `challenge_required`, `challenge_failed`, `challenge_unavailable`, `sign_in_unavailable`, `missing_parameters`) and the HTTP statuses are untouched, so a client that keys off `code` is unaffected.
  - **A caller opts in.** `KilnCMSWeb.Plugs.SetLocale` reads a locale from a leading path segment and strips it, so `POST /es/api/auth/sign_in` or `/fr/api/auth/sign_in/verify` returns the `detail` in that locale. A request with no such prefix falls back to the session locale, then to the default (English). A server-to-server client sends no session, so the default English response is byte-identical to before unless the client requests a locale prefix. This limits the real-world effect until clients opt in.
  - **Not localized.** The sign-in **alert emails** (`KilnCMS.Accounts.SignInAlert`) stay English, by [ADR 0029](../decisions/0029-security-alert-email-stays-english-until-accounts-store-a-locale.md): the request's locale is often the attacker's, not the account owner's, and a per-recipient locale would need a stored preference. Localizing them is a separate, ADR-superseding change.
  - **The breached-password verify-step behavior is unchanged.** [ADR 0085](../decisions/0085-an-administrators-password-answers-to-the-strictest-policy-of-every-site-they-administer-and-is-checked-at-sign-in-only-where-a-site-asks.md)'s rule still stands — a warn verdict is issued even if the site moved Warn→Block between the two steps — and this change does not re-read that policy at verify.
<<<<<<< HEAD
||||||| d9dde37b9

=======

<a id="restore-reopen-wait"></a>

- **When to wait 24 hours before reopening after a database restore.** [Rolling back after a database restore](../releasing.md#rolling-back-after-a-database-restore) now says: if you restore because of a break-in, or after taking someone's access away, and any node ran v1.13.x or earlier, keep the site closed until 24 hours after the last of those nodes stopped. Collaborative-editing tokens those releases created aren't tied to a session, and this release still accepts them for up to a day (#2490). They're signed with `SECRET_KEY_BASE`, which a restore keeps, so ending sessions or changing `TOKEN_SIGNING_SECRET` doesn't stop them. A routine restore, or a site where every node already ran v1.14.0 or later, needs no wait. Docs only; no code change.

>>>>>>> origin/main
## Fixed

<a id="scanner-guard-automatic-by-source"></a>

- **The scanner guard tells its own rules apart by their actor-set `source`, not by the "Automatic:" note (#3499).** The guard's automatic rules carry a fixed note, "Automatic: scanner 404s", and are created as the `:scanner_guard` system actor, which stamps `IpBlockRule.source` (`:scanner_guard`, added in v1.14.0 for #2810). `source` is `writable? false` and set from the actor, so it can't be typed; the note is just free text any admin can enter. Two places still classified a rule by that note, where an admin could copy the words and be mistaken for the guard:
  - **The rule cap.** `ScannerGuard.at_cap?/1` counted toward `max_auto_rules` every live rule whose note began "Automatic:". An admin's own rule noted "Automatic:" filled a slot and could, at the limit, stop the guard adding a real block. It now counts only rules with `source == :scanner_guard`, so an admin's rule — whatever its note — no longer consumes a cap slot.
  - **The console.** `/editor/ip-blocks` decided a rule was automatic by matching the guard's exact note. It now reads `source`. A scanner-guard rule carries an **Automatic** badge and the explanation that it was added after repeated 404s; an admin's rule with the same note gets neither. A guard rule whose note an admin later edits is still recognised as automatic.
  - **Operator-visible effect.** An admin rule noted "Automatic:" is no longer treated as automatic: it no longer counts against the cap and no longer shows the Automatic badge or explanation. Nothing migrates and the stored rules are unchanged — only how they're classified changed, and `source` has been authoritative since v1.14.0.
- **The `/editor/ip-blocks` console states that an automatic rule's refusals are logged but not alerted.** Next to the explanation, a scanner-guard rule's row now reads "Requests these automatic rules refuse are logged but raise no security alert", so an admin reading the list is not left wondering why a busy automatic block is quiet. This has been the behavior since #2810 ([Watching it](../ip-blocking.md#watching-it)); the line only surfaces it.

<a id="ip-block-refused-source-tag"></a>

- **The IP-block refusal counter is tagged by the matched rule's `source` (#3499).** `kiln_cms.ip_block.refused.count` carried a `surface` tag (`http` / `live` / `gql` / `collab` / `bridge`); it now also carries `source` (`admin` or `scanner_guard`), so a dashboard can tell operator refusals apart from automatic ones. The address is still deliberately neither a tag nor a log field. A dashboard that sums the counter across all tag values is unaffected; one that groups by tags now sees the extra dimension.

## Security

<a id="crawler-sighting-network-cap"></a>

- **The crawler-sighting table now caps how many live rows one network can create, so a spoofer can't fill it one address at a time (#3504).** The smart 404 guard's first-sighting table (`crawler_sightings`, [ADR 0095](../decisions/0095-a-search-engine-claim-nothing-can-prove-counts-toward-the-404-guard-only-on-evidence-a-real-crawler-cannot-produce.md)) grants a list-only "DuckDuckBot" claim a day's grace per client before it counts toward the miss threshold; without a cap a holder of an IPv4 `/16` could write up to 65,536 rows and restart that grace on each address. The single upsert that records a sighting now bounds the **live** rows one network — an IPv4 `/16` or an IPv6 `/48` (`KilnCMS.Security.Cidr.network_block/1`) — can create per engine at `:listing_network_cap` (default 256): a client in a network already at its cap inherits the network's **earliest live** `first_seen_at` instead of a fresh grace clock, so the network is counted once *it* (not each address) is past grace. This is owner decision (b) on #3504.
  - **Best-effort under concurrency.** The count is read under `READ COMMITTED`, so a simultaneous burst into one network can admit up to about one extra fresh row per in-flight connection before it settles at the cap. This errs open — toward not over-counting a network — and never under-counts a genuine spoofer past grace.
  - **The network is stored only as an HMAC.** A new nullable `network_hash` column holds `KilnCMS.Keys.ClientDigest.digest/1` of the network's CIDR string ([ADR 0096](../decisions/0096-client-keys-are-hmacd-under-a-key-derived-from-secret-key-base.md)), never the `/16` or `/48` in the clear, and a covering index (`crawler_sightings_network_live_index`) backs the cap's count and min.
  - **The migration is expand-safe; no action needed.** It adds the nullable column and the index only, so rolling the pin back is safe. A row written by a release before this one carries a `NULL` network, is counted against no network, and self-heals within the ≤48-hour TTL as it is rewritten.
  - **The cost.** A genuine, as-yet-unlisted crawler address inside a network a spoofer has filled is counted on the network's clock rather than its own, so it can cross the grace sooner than it would alone. It is still charged only as no user agent, and an admin can remove any block. [ADR 0095](../decisions/0095-a-search-engine-claim-nothing-can-prove-counts-toward-the-404-guard-only-on-evidence-a-real-crawler-cannot-produce.md)'s 2026-12-03 amendment records the decision and this residual.
