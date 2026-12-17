# KilnCMS Unreleased — full release notes

The long-form entries behind the Unreleased section of
[CHANGELOG.md](../../CHANGELOG.md), as they were written when each change
merged. `CHANGELOG.md` carries the one-line summary of each; this file
carries the reasoning.

## Upgrade notes

<a id="platform-client-ip-sockets-upgrade"></a>

- **Fly.io and DigitalOcean App Platform with an admin allowlist: a page's live connection is now judged on your own address as well as the page load's (#2494).** On a dual-stack network, list both your IPv4 and your IPv6 ranges, or the live connection may arrive over the family you didn't list and be refused.
  - `x-kiln-client-ip` is now reserved: Kiln strips it from every request, on every deployment. If your own proxy set a header by that name, it is now ignored.
  - No migration, no new setting. Deployments without `CLIENT_IP_HEADER` are unchanged. See *On Fly.io and DigitalOcean App Platform* in [admin-allowlist.md](../admin-allowlist.md).

<a id="new-alert-kinds-webhook-only-upgrade"></a>

- **Two new site alert kinds are on by default: `form_held_wrong_host` (#2503) and `registration_pending` (#2515).** Existing webhook endpoints don't receive `security.form_held_wrong_host` or `security.registration_pending` until an admin ticks them. On a site whose alerts go **only by webhook**, the **Security alerts reach someone** line of the security posture page reads **Review** (a kind is on with no endpoint for it) until an endpoint ticks the new kinds or they are turned off under **Security alerts** (**Form entries held for another host**, **Registration waiting**).
  - No migration, no setting. During a rolling deploy, an older node reads the new event types as unknown, as with earlier additions.

<a id="approve-registration-by-invitation-upgrade"></a>

- **Code calling `Accounts.approve_registration_by_invitation/3` must pass `invitation_id` instead of `invited_at`/`via` (#2515).** When the invitation was sent, and whether it was an invitation at all, now come from the invitation itself. A mismatched invitation is refused with `RegistrationRefused` reason `:invitation_mismatch`.

<a id="refire-follow-ups-upgrade"></a>

- **Two indexes are built CONCURRENTLY on boot, on `published_artifacts` and `webhook_deliveries` (#2584).** On a large site the first boot's migration takes longer, without blocking writes.
  - `/api/sync` clients will receive every document again after the next re-fire sweep (see [`/api/sync` reports re-rendered documents](#api-sync-reports-refires)).
  - New optional config, all with defaults: `config :kiln_cms, KilnCMS.Firing.Sweep, purge_poll_seconds: 30, purge_wait_seconds: 21600` and `config :kiln_cms, KilnCMS.Webhooks.Redelivery, cap: 100, spacing: 2`.

<a id="api-key-last-used-upgrade"></a>

- **One migration adds the nullable `api_keys.last_used_at` column (#2523).** It only adds a column, so a node on the previous release ignores it.
  - Existing keys start with no recorded use, so until each key's next request the security posture's **API keys** check counts it from its creation date. Right after the upgrade, every key created more than 90 days ago shows as unused and the check reads **Review**; each key clears on its next request.
  - No new setting, nothing breaking. See the [API key entry](#api-key-last-used).

## Added

<a id="restore-sh-decrypts-age-backups"></a>

- **`scripts/restore.sh` restores encrypted (`.age`) backups, and `scripts/backup.sh verify` checks them with the server's key (part of #3824).** Nothing writes an encrypted backup yet; the readers ship first, so that every release that can write one can also read it back.
  - **`restore.sh db`, `drill` and `media`** decrypt with the private key in the file `RESTORE_IDENTITY_FILE` names, or else the backup server's own `BACKUP_ENCRYPTION_KEY_FILE` or `BACKUP_ENCRYPTION_KEY` (both of those set is refused). For each file: the sidecar is checked over the encrypted bytes, then the file is decrypted once into nothing, which authenticates all of it, so a wrong key (the message gives the key id of the key used) or a damaged or truncated file stops there, before anything reads it. The bytes are then streamed into `pg_restore` (its listing and the load) or `tar` (the safety listing and the extraction). No decrypted copy is written to disk, and the key is never on a command line or in the output.
  - **With no key set**, an encrypted file is refused as before, and the refusal now says how to set `RESTORE_IDENTITY_FILE`. An encrypted media set given a key but no sidecar now gets the same warning, `RESTORE_REQUIRE_CHECKSUM=1` refusal and `RESTORE_ALLOW_PARTS_WITHOUT_CHECKSUM=1` rule as a plaintext one.
  - **`backup.sh verify`** with `BACKUP_ENCRYPTION_KEY_FILE` or `BACKUP_ENCRYPTION_KEY` set decrypts the newest dump and media parts the same way and lists them (`pg_restore --list`, `tar -tzf`): `dump: ok (decrypted with the key from BACKUP_ENCRYPTION_KEY_FILE)`. Without a key it stays checksum-only, now printed as `encrypted (age), and this host has no key (BACKUP_ENCRYPTION_KEY_FILE): checksum only`. With both key variables set, or a `_FILE` that can't be read, `verify` fails whatever the newest backup is.
  - **Host requirement:** decrypting needs `age` 1.3 or later and `age-keygen` on the host's `PATH`; the scripts check it with a post-quantum round trip before they decrypt anything, and `restore.sh db` and `drill` before they read the target. The image doesn't include `age` and doesn't need it: it runs neither script. Debian 13's `age` package is 1.2.1 and Ubuntu 24.04's is older, so install an upstream release.
  - No migration; nothing changes for plaintext backups. See [Restoring an encrypted backup](../backups.md#restoring-an-encrypted-backup) and the amended [ADR 0112](../decisions/0112-backups-are-encrypted-as-age-files-to-post-quantum-recipients-and-only-the-ml-kem-key-expansion-is-kilns-own-code.md).

<a id="bin-backup-decrypts-age-backups"></a>

- **`bin/backup verify` and `bin/backup preflight` (and `mix kiln.backup.verify` / `mix kiln.backup.preflight`) decrypt encrypted (`.age`) backups with a key, in memory (part of #3824).** These are the in-app readers that follow the shell ones above; nothing writes an encrypted backup yet.
  - **The key** is `--identity-file ABS_PATH` (an age post-quantum key file, `AGE-SECRET-KEY-PQ-1…`; a relative path is a usage error), or else, on a key-mode node, `BACKUP_ENCRYPTION_KEY_FILE` / `BACKUP_ENCRYPTION_KEY`. A recipient-mode node holds no key, so without `--identity-file` it checks only the encrypted files' checksums, as before. The commands decrypt in the release's own VM and don't need `age` on the host, but they do need ML-KEM-768 (OTP built against OpenSSL 3.5 or later, as in the image).
  - **What verify checks.** Each encrypted file gets a new `decrypt` check: the whole file is decrypted into nothing, which authenticates every chunk, and a dump that passes is then streamed into `pg_restore --list`'s standard input. The line names the key by its short id; in `--json` the check carries `key_ids`, the full ids the backup recorded. Media parts are authenticated only. Failures are told apart: `wrong_key` (naming the keys the file needs), `header_damaged`, `wrong_key_or_damaged`, `damaged`, `decrypt_changed` (the file changed between the two passes), `no_ml_kem`, `key_unreadable`.
  - **What the preflight reports.** The same `decrypt` lines in its Backup section, then the dump's listing and migration versions read from the decrypted stream. Without a key an encrypted component blocks (`encrypted`) as before, and its detail now names `--identity-file`. A file that doesn't decrypt blocks (`wrong_key`, with the needed key ids in `values`, `header_damaged`, `wrong_key_or_damaged`, `encrypted_damaged`).
  - **A key that was asked for and couldn't be used fails.** No ML-KEM-768, or a configured key that can't be read now, fails `verify` and blocks the preflight, rather than being skipped. An `--identity-file` that can't be read or doesn't hold exactly one key ends the command (`identity_file_unreadable`, `identity_file_invalid`) without printing the file.
  - **No plaintext on disk, no key in the output.** The plaintext exists only in memory and on its way into `pg_restore`, so the preflight still opens nothing for writing. When `verify` decrypts, it turns off Erlang's crash file first and works in a process that logs nothing, as `preflight` does (new `verify` codes: `crash_files_on`, `deadline` after 24 hours, `internal`).
  - **Changed for every `bin/backup verify`:** like `preflight`, it now turns off core files before it starts the VM, and refuses to run when it can't (`core_limit`, "couldn't turn off core files, so verify read nothing"). The usage errors of every `bin/backup` command no longer echo an argument that looks like an age secret key. The skipped listing of an encrypted dump without a key now ends "pass --identity-file <key file> to decrypt it".
  - No migration, no new setting; nothing changes for plaintext backups. See [Check an encrypted backup before you restore it](../backups.md#check-an-encrypted-backup-before-you-restore-it), [An encrypted backup](../backup-cli.md#an-encrypted-backup) and the amended [ADR 0112](../decisions/0112-backups-are-encrypted-as-age-files-to-post-quantum-recipients-and-only-the-ml-kem-key-expansion-is-kilns-own-code.md).

<a id="form-held-wrong-host-alert"></a>

- **Security alert for entries held on the wrong host (#2503).** The first time a form holds an entry because its human-verification check was completed on a host this deployment doesn't serve (almost always a headless site missing from `CHALLENGE_HOSTNAMES`), Kiln records a `form_entry_held_wrong_host` security event and raises the new site alert `form_held_wrong_host`: the bell, an email to the site's admins naming the form and the fix, and the webhook event `security.form_held_wrong_host`.
  - Once per form, not per entry; the Entries tab notice keeps the count. The event names the form only (`form_id`, `form_slug`), never the visitor's address, the entry or the reported host.
  - Like every kind it is debounced to one alert per site every 15 minutes, so another form's first hold in that window is only counted in the summary; the security log lists every form.
  - On by default; turn it off under **Security alerts** → **Form entries held for another host**. See [Review held submissions](../human-verification.md#review-held-submissions) and the [upgrade note](#new-alert-kinds-webhook-only-upgrade).

<a id="registration-bulk-reject"></a>

- **Registrations: bulk reject, rejected-address warnings, and a registration-waiting alert (#2515).**
  - **Reject many at once.** On **Registrations** a standing admin can tick rows and click **Reject selected**, or reject every applicant who never confirmed their address and registered more than N days ago (1–365). Each row is rejected exactly as a single click would be: its own transaction, its decision email, its erasure if the site erases unconfirmed applicants, and its own *Registration rejected* entry in the security log, now carrying `bulk: true`. A run handles at most 100 rows and reports "N rejected, K kept, S skipped". A confirmed applicant is never rejected by the age-based run, even one who confirms while it runs. Temporary admins, editors and other sites' admins are refused.
  - **Rejected addresses are flagged.** Inviting an address whose registration here was rejected warns you on Registrations and on Team, before and after sending. The pending invitation shows a **Rejected here** badge, and **Resend** now asks for confirmation.
  - **Clearer settings.** The reject dialog no longer promises an erasure that may not happen. The "single sign-on accounts wait for approval" switch is greyed out, with a link to set up single sign-on, while the site has no provider of its own.
  - **Bell links go to the right site.** The registration notice in the bell now opens the queue on the site's own console host, as the email does. Older notices keep their old link.
  - **New security alert `registration_pending`.** When someone waiting for approval confirms their address, the security log records *Registration waiting: address confirmed* (`registration_confirmed`). The site raises a `registration_pending` alert, which is on by default and **sent only to webhooks** subscribed to the new event `security.registration_pending`. Admins already get the registration notice and its email.
  - No migration. See [Reject many registrations at once](../account-administration.md#reject-many-registrations-at-once) and the upgrade notes ([new alert kinds](#new-alert-kinds-webhook-only-upgrade), [`approve_registration_by_invitation`](#approve-registration-by-invitation-upgrade)).

<a id="refire-follow-ups"></a>

- **Re-render follow-ups: scoped sweeps, one purge per site, a feed reason and bulk webhook redelivery (#2584).**
  - **`mix kiln.refire_all`** gains `--org <uuid>` and `--site <slug|domain>` (`Sweep.run_org/2`). A `--notify` sweep now queues `KilnCMS.Firing.SweepPurgeWorker` per site, which purges the CDN once that site's sweep fires finish; it waits at most 6 hours.
  - **Change feed.** `updated` events from a re-render carry `reason: "refire"` in their SSE data; an edit's frame is unchanged.
  - **Redeliver failed.** `/editor/webhooks` gains **Redeliver failed** per endpoint: an admin-only bulk resend of failed deliveries since a time. It sends the newest per document, never twice, only documents still published, 100 at a time and 2 seconds apart. Events dispatched while an endpoint was disabled have no row; re-announce the site or use `/api/sync`.
  - [ADR 0114](../decisions/0114-the-artifact-validator-is-a-digest-of-the-body-served-and-a-notifying-sweep-announces-only-to-delivery.md) records why the artifact validator is a body digest and why a notifying sweep announces to delivery only. See [Re-render published content after an upgrade](../releasing.md#re-render-published-content-after-an-upgrade), [Recover after an auto-disable](../webhooks.md#recover-after-an-auto-disable) and the [upgrade note](#refire-follow-ups-upgrade).

<a id="api-key-last-used"></a>

- **API keys record their last use (#2523).** Each API key now records the last time it authenticated a request, on every surface that takes a key: JSON:API, GraphQL, `/mcp`, the change feed, the visual-editing bridge socket and `POST /api/keys/rotate`. The time is written at most once an hour per key.
  - **Operations → API keys** shows it in a new **Last used** column ("Never" for a key that hasn't been used).
  - The security posture page's **API keys** check (`core.api_keys`) now flags a key **not used for 90 days**, counting from its creation if it has never been used, instead of any key created more than 180 days ago. A key used every day no longer turns the check to Review just for being old. The 365-day expiry finding is unchanged.
  - The check's JSON facts gain `unused_for_90_days`; `older_than_180_days` is still reported but no longer changes the result.
  - Recording a use never fails a request; the first request per key each hour makes one short inline write, and a failed write is tried again a minute later. A rotated key's successor starts with no recorded use.
  - See *API keys* in [security-posture.md](../security-posture.md), *API keys (third-party access)* in [api.md](../api.md) and the [upgrade note](#api-key-last-used-upgrade).

<a id="sdk-security-notices"></a>

- **Security notices for the plugin SDK (#2626).** A security notice on kilncms.dev that named `kiln_plugin`, the plugin SDK built into Kiln, used to match nothing: the core check read only `kiln_cms`, and the plugin check read only installed plugins. **Security notices for Kiln** (`core.security_notices`) now also places those notices against the SDK version this build loaded.
  - When a notice lists affected ranges per package, the check reads the SDK's own range.
  - A covering notice is **Fix now** at any severity: "A security notice covers the plugin SDK this Kiln bundles (kiln_plugin 1.7.0)." Updating Kiln updates the SDK.
  - A notice that can't be placed, or an SDK version that can't be read while a notice names it, is **Unknown**.
  - The JSON report gains the facts `sdk_version`, `sdk_affected`, `sdk_unplaceable` and `sdk_notices`. System's **Updates** card shows the same answer and now links to the guide.
  - [ADR 0116](../decisions/0116-a-security-notice-matches-on-its-affected-range-alone-and-patched-versions-are-only-displayed.md) records the rule for every notice: the affected range alone decides, and patched versions are only displayed. No migration, no setting. See *Security notices for Kiln* in [security-posture.md](../security-posture.md).

<a id="people-list-field"></a>

- **A person (`:user`) custom field can hold several people (#2681).** Choose **Several people** on a User field, and optionally set **How many people** (`min_items`/`max_items`).
  - Each person a writer adds is checked against the site's people; a refusal names the position, for example "item 2 must be a person on this site". A person listed twice is kept once, and the editor's order is kept.
  - Someone who has since left the site stays in the list, shown as **Unavailable**, until an editor removes them; adding them again later is refused.
  - The field is private, like any person field. Readers allowed to see it can filter with `has`, `has_all`, `has_none` and `count`; it can't be sorted.
  - Narrowing the field back to **One person** keeps the first person of each list.
  - No migration. See *Let a person field hold several people* in [extending-content.md](../extending-content.md).

<a id="list-field-columns"></a>

- **List fields in the content list and in exports (#2679).** Lists of values, multiple selects and lists of people can be picked as content list columns. A cell shows the items joined with ", ".
  - The filter row offers **Has**, **Doesn't have**, **Number of items** (an exact count) and **is empty**. Lists of date-times offer only the last two.
  - CSV export joins the items with `"; "` and applies the formula-injection guard to each text item, so `=cmd; mint` exports as `'=cmd; mint`. JSON export gives the list as an array.
  - List fields that saved column choices used to leave out now appear in the column picker. Nothing is added to a saved view by itself.
  - See [extending-content.md](../extending-content.md).

<a id="formulas-read-lists"></a>

- **Formulas read list fields (#2682).** `sum`, `avg` (new), `min` and `max` spread a list into its items. `count` (new) counts the items that are not blank.
  - `min` and `max` compare numbers; when there is no number, they compare dates and date-times, applying any offset first.
  - `join(" / ", tags)` puts the separator between the items.
  - Anywhere a list is read as text (interpolation, `upcase`, a title template), its items are joined with ", ". A title can read "Mint, Sage blend". A slug pattern's `[field:tags]` slugifies the items: `mint-sage`.
  - This changes what existing formulas, titles and slugs produce; see the [Changed entry](#formulas-read-lists-change). See *Read a list in a formula* in [extending-content.md](../extending-content.md).

## Changed

<a id="api-sync-reports-refires"></a>

- **`/api/sync` reports re-rendered documents (#2584).** Deltas used to be read from version rows only, so a re-render (`mix kiln.refire_all`, a fragment or custom-field change) never reached a mirror. Deltas now also read the artifacts' `fired_at`, through a covering partial index, and classify each document by its current state as before: only public documents become upserts, and only previously disclosed ones become tombstones. A re-fired document keeps its `updated_at`; after an upgrade sweep, expect the next deltas to carry most of the site.
  - The change feed's resume replay still reads edits only. See [Sync (delta) API](../api.md#sync-delta-api).

<a id="formulas-read-lists-change"></a>

- **Formulas, titles and slugs now read list fields instead of skipping them (#2682).** A formula, title template or slug pattern that read a list field used to treat it as empty. It now reads the items, as described in [Formulas read list fields](#formulas-read-lists).
  - Stored computed values are not backfilled: each record picks up the new value on its next save (or fire). The field page's formula note says so too.

## Fixed

<a id="upsert-role-granted"></a>

- **No false `role_granted` from a membership that already existed (#3921).** The billing recompute and `KilnCMS.Accounts.LegacyAffiliation.ensure_default_membership` create a site membership as an upsert that changes nothing on conflict, so that two writers racing for one account don't abort each other's transaction. When the row was already there, the upsert hands it back unchanged. `KilnCMS.Security.Changes.RecordRoleChange` still treated it as a new membership and recorded `role_granted` naming that row's role. After a race or a repeat run, the security log showed a grant that never happened, and it could read `admin`.
  - The change now records nothing for a create whose returned row is not the row the insert generated: same id check as `audiences_changed` (#3395). A membership the upsert does insert still records `role_granted` as before.
  - The false entries could not grant access: the upsert wrote nothing. Entries already in the log stay there. A `role_granted` with `via: legacy_carry` or no actor, for an account whose membership predates the event, may be one of these.
  - No migration, no setting.

<a id="platform-client-ip-sockets"></a>

- **Live connections see the visitor's address on Fly.io and DigitalOcean App Platform (#2494).** Live connections, collaborative editing and the visual-editing socket now see the visitor's address, so the admin allowlist, IP block list and sign-in limits judge the visitor rather than the platform proxy.
  - Kiln writes the honoured `CLIENT_IP_HEADER` value into its own `x-kiln-client-ip` header before anything else runs, because WebSocket handshakes only carry `x-` headers. It removes any `x-kiln-client-ip` a request arrives with, on every deployment, so a visitor can't choose it.
  - Collaborative editing no longer refuses to connect on Fly and App Platform while an admin allowlist is on.
  - Deployments without `CLIENT_IP_HEADER` are unchanged; Railway already worked. Behind your own proxy that sets only `Forwarded:`, the 5-minute page stamp still applies.
  - The admin allowlist and IP block screens link their lock-out recovery guides. See [ADR 0115](../decisions/0115-the-endpoint-copies-a-trusted-platform-client-address-header-into-an-app-owned-x-header-that-sockets-read-and-clients-can-never-set.md) and the [upgrade note](#platform-client-ip-sockets-upgrade).
