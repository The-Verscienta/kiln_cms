# KilnCMS Unreleased — full release notes

The long-form entries behind the Unreleased section of
[CHANGELOG.md](../../CHANGELOG.md), as they were written when each change
merged. `CHANGELOG.md` carries the one-line summary of each; this file
carries the reasoning.

## Upgrade notes

<a id="backup-encryption-recipient-cap-upgrade"></a>

- **`BACKUP_ENCRYPTION_RECIPIENT` and `BACKUP_ENCRYPTION_KEY` together now allow at most 16 keys, and a node set with more doesn't boot (part of #3824).** The variables shipped in 1.16.0 with no limit. The count is of the combined list: each recipient given once, however often it is repeated, plus the key's own recipient in key mode. The boot error names the variables, never a value: "BACKUP_ENCRYPTION_RECIPIENT gives 17 recipients (with the key's own, from BACKUP_ENCRYPTION_KEY_FILE); at most 16 are allowed. Backups are not written in plaintext instead; remove some." `scripts/backup.sh db`, `media` and `all` refuse the same count before they dump.
  - **Why 16.** A backup records the key ids of every key it was encrypted to, and an artifact holds at most 16 (`KilnCMS.Backups.Artifact`), so a backup to more could not say which keys open it.
  - **Before you upgrade,** count the keys on every node and remove some if there are more than 16. No migration; rolling back lifts the cap.

<a id="backup-encryption-mixed-versions-upgrade"></a>

- **Turn backup encryption on only after every node runs this release: a node on an older release ignores the setting for the backups it starts or resumes itself (part of #3824).** A 1.16.x node reads the encryption variables but never applies them.
  - **Mixed cluster.** Each backup records, when it starts, the keys it is encrypted to, and every later step seals to them on whichever node runs it. Those later steps are queued under step names older releases don't know (`sealed:dump`, `sealed:archive`, …), so an older node that fetches one waits (30 s at a time, up to 20 times), then gives it back and in the end cancels it, writing nothing; a node on this release runs it in the meantime. An encrypted backup is never finished in plaintext. A backup an older node starts itself is plaintext, though: upgrade every node, then set the variables and restart.
  - **Rollback.** Rolled back to 1.16.x with the variables still set, new backups are plaintext again, and nothing says so: the Settings tab shows the old "Not applied to backups yet" note. A backup this release started encrypted and left running ends canceled on 1.16.x, with nothing written in plaintext. Don't **resume** such a backup from a 1.16.x node: its own resume rebuilds the dump and media in plaintext beside the `.age` files. Start a fresh backup instead, or resume it after upgrading again. If a node on this release later meets a step an older release queued for that backup, it fails the backup rather than mixing the two. Encrypted backups already written stay encrypted, and 1.16.x can't decrypt them: restore them with this release's tools or with `age` 1.3 or later ([Restoring an encrypted backup](../backups.md#restoring-an-encrypted-backup)).
  - No migration. A host that runs `scripts/backup.sh` from cron is on whatever copy of the script it has: update it with the release, or its backups stay plaintext.

<a id="installation-wide-sign-in-check-upgrade"></a>

- **With a human-verification provider, browser password sign-ins are now asked for the check while failed sign-ins across many accounts are past the alert's thresholds, unless the browser signed in to that account before.** This is on by default from the upgrade, on every deployment with a usable provider and `CHALLENGE_SIGN_IN` not `off`. Without a provider nothing changes: the count still only records `sign_in_velocity_exceeded` and raises the `sign_in_velocity` alert.
  - The thresholds are the alert's: 50 email addresses with a failure none of them has resolved, or 500 failures, in one 15-minute window. The check stays on while the current window or the one before is past either, so it ends only after a whole window below both.
  - While it is on, a browser that cannot show the widget (JavaScript off, a content blocker, a site domain not on the provider's key) cannot sign in with a password unless it carries a known-device cookie for that account. Passkeys, sign-in links and single sign-on are never asked. Check that every site's domain is on the provider's key before you upgrade.
  - To keep the alert and drop the check, set `KILN_SIGN_IN_INSTANCE_CHALLENGE=false` and restart. An unrecognized value is ignored with a boot warning.
  - Known-device cookies are issued from the first sign-in after the upgrade, so right after it no browser has one yet.
  - `CHALLENGE_API_SIGN_IN`'s default is deprecated (see [Deprecated](#challenge-api-sign-in-default-deprecated)). A deployment with a usable provider that has not set it now logs one warning at boot and the **Human verification** posture check says **Review**. Set it to `true` or `false`.
  - No migration. Rolling the pin back stops the installation-wide check and the API's per-client count; browsers keep their known-device cookies, which an older release never reads.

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

## Added

<a id="backups-encrypted-at-creation"></a>

- **Backups are encrypted when they are written (part of #3824, ADR 0112).** With `BACKUP_ENCRYPTION_KEY_FILE` (or `BACKUP_ENCRYPTION_KEY`) or `BACKUP_ENCRYPTION_RECIPIENT` (or its `_FILE`) set, every new backup's data files are age files to every configured key: the in-app dump and media parts (**Back up now**, schedules, console backups, the backups before an editor operation), the pre-migrate dump, and `scripts/backup.sh db`, `media` and `all`. With none set, nothing changes: same names, same bytes. The readers that decrypt these files ship in the same release (entries below), so every release that writes one can read it back.
  - **Files.** Each is its plaintext name with `.age` added (`kiln-db-<stamp>.dump.age`, `kiln-media-<stamp>.part01.tar.gz.age`). Sidecar lines and manifest `sha256` are of the ciphertext, and each manifest entry adds `"encrypted": true` and `key_ids`, the full `sha256:` ids of every key. The off-site copy and every destination get the `.age` files. Backups taken before stay plaintext; nothing re-encrypts them.
  - **One decision per backup.** An in-app backup's start step reads the setting once and records the recipients (public keys only) in its work state; every later step seals to those, on whichever node runs it. Its log opens with "Encrypting this backup's files to N key(s): …" and the short ids. A backup resumed after the setting changed (on, off, other keys) is refused, "Resume refused: backup encryption … is set differently from when it started …": start a fresh backup. A recent dump is reused before migrations only when it matches the setting.
  - **Fail closed.** Configured but unusable (no ML-KEM-768 in the app, recipients that can't be read, more than 16 keys, no `age` 1.3 for `backup.sh`, a bad recipient) fails the backup at its start, before anything is written; a file that can't be sealed fails its step without a retry. Nothing is written in plaintext instead, and every message names the variable, never its value.
  - **How.** `pg_dump` and `tar` still write a plaintext file first, owner-only from the moment it is created: a dump written to a pipe has no data offsets, and `pg_restore -j` could not restore it in parallel. The file is checked (`pg_restore --list`, `tar -tzf`), encrypted into the `.age` file's own `.partial`, its size checked against the plaintext's, and only then is the plaintext removed and the `.age` file renamed into place. Before migrations, encrypting counts against `BACKUP_BEFORE_MIGRATE_TIMEOUT_MINUTES`.
  - **Disk.** Encrypting needs about twice a dump's size free, and a media set's size plus its largest part; the free-space checks of the app and `backup.sh` ask for that.
  - **`scripts/backup.sh`** reads the same four variables with the app's rules and needs `age` 1.3 or later and `age-keygen` on the host whenever one is set; it checks with a post-quantum round trip before it dumps. Recipients reach `age` through a pipe, and the key only `age-keygen -y`'s standard input, never a command line or a file. Cron needs the variables on its own line.
  - **Settings.** A set encryption row now carries the note **Applied to new backups** in place of **Not applied to backups yet**.
  - **Error reports.** A backup step's Sentry events now drop their stack frames' variables (`KilnCMS.Jobs.PrivateArgs.frames_private?/1`), since a frame can hold the plaintext being sealed; its arguments stay.
  - No migration. Upgrade order, the 16-key cap and the rollback hazard: [Upgrade notes](#backup-encryption-mixed-versions-upgrade). How to turn it on: [Encrypting backups](../backups.md#encrypting-backups).

<a id="known-device-cookie"></a>

- **A browser that completed a sign-in is recognised for that account on that site.** Kiln now sets a known-device cookie on every browser sign-in that completed every step: a password (with the second factor, when the account has one), a passkey, a sign-in link, single sign-on, a completed password reset. It is not set for a password still waiting for its second factor, by `POST /api/auth/sign_in`, or when the remember-me cookie restores a session.
  - **What it does.** While the client's network or the installation is under pressure from failed sign-ins across many accounts, the browser is not asked for the human-verification check when it signs in again to the same email address on the same site. It lifts nothing else: the check after 3 attempts on an address, the check after 5 failed sign-ins from a client address, and the account's budget of 20 attempts all still apply. Any other address typed in that browser is treated as from a browser with no cookie.
  - **The cookie.** `__Host-kiln_known_device` (`kiln_known_device` over plain HTTP in development), `HttpOnly`, `SameSite=Lax`, `Path=/`, no `Domain`, 90 days, renewed by each completed sign-in and kept at sign-out. Up to three entries, each an account id, a digest of the address, the site's id, a stamp over the account's credentials and the time it was issued, all encrypted (AES-GCM) under `secret_key_base`. Nothing is stored on the server.
  - **What voids an entry.** A password change or reset, an authenticator-app (TOTP) reset or new enrolment, an email change, erasure or deletion of the account, and rotating `secret_key_base`. Not passkey changes, **Sign out everywhere**, or a site's **Sign out everyone**: the cookie signs nobody in.
  - **No-store sign-in pages.** The sign-in page passes the cookie's encrypted value to its LiveView inside the page, so the sign-in, registration, second-factor, unlock and other `/auth` pages are now sent `Cache-Control: private, no-store`.
  - **Privacy.** It is set only for people who signed in, never for visitors, and read only on the sign-in pages. If your cookie notice lists cookies by name, add it. See [Privacy](../human-verification.md#privacy) and [data flows](../data-flows.md).
  - Guide: [Browsers that signed in before](../human-verification.md#browsers-that-signed-in-before). Decision: [ADR 0116](../decisions/0116-a-browser-that-signed-in-to-an-account-before-is-known-to-that-account-only-and-installation-wide-pressure-asks-every-other-browser-sign-in-for-the-check.md).

<a id="installation-wide-sign-in-check"></a>

- **Installation-wide pressure asks browser sign-ins for the human-verification check.** Failed sign-ins spread thinly over many accounts and networks stayed under every per-account, per-address and per-network check; past the installation's thresholds they only raised an alert. Now, while the installation is past either `sign_in_velocity` threshold (`instance_distinct` 50, `instance_failures` 500) in the current window or the one before, every password sign-in on `/sign-in` and the no-JavaScript form needs the check, unless the browser's known-device cookie vouches for the address typed. The widget is drawn from page load for a browser with no known-device cookie for the site.
  - **Where.** Only with a usable provider and `CHALLENGE_SIGN_IN` not `off`. Never on `POST /api/auth/sign_in`, whose clients usually cannot draw the widget. Nothing is refused for it: a sign-in that solves the check goes on to the password as usual.
  - **Switch.** `KILN_SIGN_IN_INSTANCE_CHALLENGE` (default `true`); `false` keeps the event and the alert and asks no sign-in for it. In Elixir config it is `instance_challenge` on `KilnCMS.Accounts.SignInVelocity`, beside `cache_ms` (5 seconds, how long each node keeps its reading). A node that counts a crossing switches on at once; the others follow within `cache_ms`.
  - **A busy node.** A sign-in asked for the check only by crowd pressure (its network, or the installation) is let through as during a provider outage when the node cannot run the check, up to `ip_closed_after` failed sign-ins from its client address and within the account's budget, rather than refused. One that its address's or its client address's own count asked for is still refused.
  - **What it costs.** About 50 failed sign-ins on made-up addresses per window keep it on. While on, a browser that cannot show the widget and has no known-device cookie for the account cannot use a password; passkeys, sign-in links, single sign-on and the switch remain.
  - **Where it shows.** The `sign_in_velocity_exceeded` event gains `installation_challenge` (boolean); the `sign_in_velocity` alert email adds a paragraph saying browser sign-ins are now asked for the check and how to turn it off. `[:kiln_cms, :sign_in, :velocity]` gains `event: :instance_pressure` (a sign-in asked because of it), `event: :instance_pressure_state` with `state: :on | :off` (a node's reading changed) and `event: :known_device` with `axis: :network | :instance` (a cookie lifted the check); `:network_pressure` is now also emitted on the API sign-in from IPv6 clients.
  - Guide: [Installation-wide pressure](../human-verification.md#installation-wide-pressure). Decision: [ADR 0116](../decisions/0116-a-browser-that-signed-in-to-an-account-before-is-known-to-that-account-only-and-installation-wide-pressure-asks-every-other-browser-sign-in-for-the-check.md).

<a id="restore-sh-decrypts-age-backups"></a>

- **`scripts/restore.sh` restores encrypted (`.age`) backups, and `scripts/backup.sh verify` checks them with the server's key (part of #3824).** The readers landed before the producers (above), so that every release that can write one can also read it back.
  - **`restore.sh db`, `drill` and `media`** decrypt with the private key in the file `RESTORE_IDENTITY_FILE` names, or else the backup server's own `BACKUP_ENCRYPTION_KEY_FILE` or `BACKUP_ENCRYPTION_KEY` (both of those set is refused). For each file: the sidecar is checked over the encrypted bytes, then the file is decrypted once into nothing, which authenticates all of it, so a wrong key (the message gives the key id of the key used) or a damaged or truncated file stops there, before anything reads it. The bytes are then streamed into `pg_restore` (its listing and the load) or `tar` (the safety listing and the extraction). No decrypted copy is written to disk, and the key is never on a command line or in the output.
  - **With no key set**, an encrypted file is refused as before, and the refusal now says how to set `RESTORE_IDENTITY_FILE`. An encrypted media set given a key but no sidecar now gets the same warning, `RESTORE_REQUIRE_CHECKSUM=1` refusal and `RESTORE_ALLOW_PARTS_WITHOUT_CHECKSUM=1` rule as a plaintext one.
  - **`backup.sh verify`** with `BACKUP_ENCRYPTION_KEY_FILE` or `BACKUP_ENCRYPTION_KEY` set decrypts the newest dump and media parts the same way and lists them (`pg_restore --list`, `tar -tzf`): `dump: ok (decrypted with the key from BACKUP_ENCRYPTION_KEY_FILE)`. Without a key it stays checksum-only, now printed as `encrypted (age), and this host has no key (BACKUP_ENCRYPTION_KEY_FILE): checksum only`. With both key variables set, or a `_FILE` that can't be read, `verify` fails whatever the newest backup is.
  - **Host requirement:** decrypting needs `age` 1.3 or later and `age-keygen` on the host's `PATH`; the scripts check it with a post-quantum round trip before they decrypt anything, and `restore.sh db` and `drill` before they read the target. The image doesn't include `age` and doesn't need it: it runs neither script. Debian 13's `age` package is 1.2.1 and Ubuntu 24.04's is older, so install an upstream release.
  - No migration; nothing changes for plaintext backups. See [Restoring an encrypted backup](../backups.md#restoring-an-encrypted-backup) and the amended [ADR 0112](../decisions/0112-backups-are-encrypted-as-age-files-to-post-quantum-recipients-and-only-the-ml-kem-key-expansion-is-kilns-own-code.md).

<a id="bin-backup-decrypts-age-backups"></a>

- **`bin/backup verify` and `bin/backup preflight` (and `mix kiln.backup.verify` / `mix kiln.backup.preflight`) decrypt encrypted (`.age`) backups with a key, in memory (part of #3824).** These are the in-app readers that follow the shell ones above.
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

## Changed

<a id="api-sign-in-per-client-count"></a>

- **`POST /api/auth/sign_in`, with `CHALLENGE_API_SIGN_IN` on, counts attempts on an address per client, with a ceiling across clients, and reads the network count for IPv6 clients only.** Before, 3 attempts on an address from anywhere made every API sign-in to it ask for a check, so failures from one place could make an app signing its users in from its own servers draw a widget it may not be able to show.
  - The 3 free attempts are now counted per address **and** client (the IPv4 address or the IPv6 `/64`). A sign-in that completes from a client clears that client's count. The browser keeps one count per address.
  - So that spreading attempts over many clients cannot spend the account's budget of 20, and pause the account, without meeting a check, the API also asks once the address has had 10 attempts in all, from every client and both doors (`api_account_ceiling`, held at least one below the account's budget).
  - The API sign-in now asks an IPv6 client whose `/56` has failed sign-ins on 10 different addresses that none has resolved, as `/sign-in` does. Never an IPv4 client: a `/24` is often shared (a cloud provider's range, a carrier-grade NAT). Installation-wide pressure is never read here.
  - With `CHALLENGE_API_SIGN_IN` off (the default) nothing changes. The per-client count uses a new key, so it starts at zero after the upgrade. No migration.

<a id="human-verification-posture-api-sign-in"></a>

- **The Human verification posture check says why `POST /api/auth/sign_in` is not challenged.** With a usable provider and sign-in checks on, it says **Review** in three ways: `CHALLENGE_API_SIGN_IN` not set ("A later release will ask them by default: set it to true to ask them now, or to false to keep today's behaviour."), set to a value Kiln cannot read ("...so it was ignored... Set it to true or false."), or set to `false`. Its facts gain `api_sign_in_setting` (`"true"`, `"false"`, `"unset"` or `"unrecognized"`). See [Security posture](../security-posture.md#human-verification).

<a id="api-sync-reports-refires"></a>

- **`/api/sync` reports re-rendered documents (#2584).** Deltas used to be read from version rows only, so a re-render (`mix kiln.refire_all`, a fragment or custom-field change) never reached a mirror. Deltas now also read the artifacts' `fired_at`, through a covering partial index, and classify each document by its current state as before: only public documents become upserts, and only previously disclosed ones become tombstones. A re-fired document keeps its `updated_at`; after an upgrade sweep, expect the next deltas to carry most of the site.
  - The change feed's resume replay still reads edits only. See [Sync (delta) API](../api.md#sync-delta-api).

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

## Deprecated

<a id="challenge-api-sign-in-default-deprecated"></a>

- **The default of `CHALLENGE_API_SIGN_IN` (off) is deprecated.** A later release will challenge `POST /api/auth/sign_in` by default wherever a usable human-verification provider is configured. An unset value changing meaning waits for a major release (overlay contract), so that release is **2.0.0**, and no earlier than **2027-06-17**.
  - Nothing changes in this release: unset still means off, `true` and `false` work as before.
  - A deployment with a usable provider that has not set it logs one warning at boot, and the **Human verification** posture check says **Review** until it is set. An unreadable value is ignored (it stays off), warns at boot, and is named by the posture check.
  - What to do: set `CHALLENGE_API_SIGN_IN=true` if every client that signs in with a password can draw the widget, or `CHALLENGE_API_SIGN_IN=false` to keep today's behaviour after the default changes. Apps that sign people in with a password should handle `401` `challenge_required` and `challenge_failed` and `503` `challenge_unavailable` before then, or move to API keys. See [For API clients](../human-verification.md#for-api-clients) and [the API guide](../api.md#human-verification).
  - Recorded in [ADR 0020](../decisions/0020-human-verification-is-deployment-wide-and-fails-open-only-within-the-sign-in-budget.md), "Amendment (1.17.0, 2026-12-17)".

