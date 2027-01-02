# Secrets rotation runbook

How to replace each secret a KilnCMS deployment depends on, and what breaks
while you do it. Written to be followed
during an incident, against a *running* deployment — so every step below is
what the code actually does, not what would be reasonable.

Pairs with [`backups.md`](backups.md) (the env snapshot is part of the backup)
and closes residual risk 13 in [`threat-model.md`](threat-model.md). The
canonical list of every variable is
[`environment-variables.md`](environment-variables.md); this document is only
about the ones that are *secret*, and only about replacing them.

---

## The three facts that shape every procedure here

**1. There is no hot reload.** Every secret below is read from the environment
in [`config/runtime.exs`](../config/runtime.exs), which a release evaluates
**once, at boot**, before the supervision tree starts. Changing a variable on a
running container changes nothing. Every rotation in this document therefore
ends in a restart, and on the reference deployment (a single Coolify app on one
VPS — see [`deploy.md`](deploy.md)) a restart is a brief full outage, not a
rolling one. Plan the window.

**2. Almost nothing here supports two keys at once.** Not the session cookie,
not the auth tokens, not the object store. Where a graceful transition exists,
it is usually because the *provider* (Postgres, S3) can hold two credentials,
not because Kiln can. The one exception is data at rest: `KilnCMS.Keys.Vault`
reads under `PREVIOUS_SECRET_KEY_BASE` too while a `SECRET_KEY_BASE` rotation
is in progress (#1487). Sections that say "hard cutover" mean it.

**3. Two secrets are not interchangeable, even though both sign things.**

| | `SECRET_KEY_BASE` | `TOKEN_SIGNING_SECRET` |
|---|---|---|
| Signs/encrypts | the session cookie, every `Phoenix.Token` (preview links, content-password grants, the collab socket token, the 2FA pending blob, `/api/sync` and change-feed cursors, direct-upload and backup-download tokens, the emailed-code enrollment proof), keyset pagination cursors, the address check in sign-in unlock links, signed image-transform URLs unless `KILN_IMAGE_TRANSFORM_KEY` is set, and the keys rate-limit counters and crawler sightings are stored under | the AshAuthentication JWTs (session token, bearer tokens, remember-me, magic links, password resets, email confirmations, sign-in unlock links) |
| Also **encrypts data at rest** | **yes** — `KilnCMS.Keys.Vault` | no |
| Rotation loses data | **only if done out of order**: the old value must stay readable until the re-encryption task has run (see below) | no |
| Blast radius | everyone signed out; sign-in and rate-limit budgets, active sign-in pauses and crawler sightings restart; every `/api/sync` and change-feed cursor stops working, and so does every signed image URL in pages already rendered (unless `KILN_IMAGE_TRANSFORM_KEY` is set); **plus** silent loss of database-stored key material if the old value is retired too early | everyone signed out |

Rotating `SECRET_KEY_BASE` is the one operation in this document where the
*order* of the steps decides whether data survives. Read its section in full
before you run it.

## Preconditions for any rotation

- [ ] A **verified** backup exists and is off-site
      ([`backups.md`](backups.md)). A rotation that goes
      wrong is recovered by restoring, and a `SECRET_KEY_BASE` restore needs
      the *old* value too.
- [ ] The current env snapshot is in your password manager, and you can still
      read the **old** value of whatever you are about to replace. Several
      procedures below need it.
- [ ] You know which of the two questions you are answering. They have
      different answers:
      - *"A secret leaked and I must invalidate it"* → rotate, accept the
        breakage, follow the section.
      - *"I want every user signed out"* → you probably do **not** need a
        rotation. See [Signing everyone out without rotating
        anything](#signing-everyone-out-without-rotating-anything).

---

## Signing everyone out without rotating anything

Worth stating first, because it is the request that most often arrives dressed
as "rotate the secrets", and it is far cheaper.

`KilnCMS.Accounts.User` sets both `store_all_tokens?` and
`require_token_presence_for_authentication?`
([`lib/kiln_cms/accounts/user.ex`](../lib/kiln_cms/accounts/user.ex)), so every
minted JWT has a row in the `tokens` table and the browser session stores the
**token**, not just a subject. Authentication therefore checks the database on
every request, and the database is a lever you can pull without restarting
anything. Convert every stored token into a revocation:

```sql
-- Ends every browser session, API bearer token and remember-me cookie, and
-- every unused password-reset, magic-link and other emailed link.
UPDATE tokens SET purpose = 'revocation' WHERE purpose <> 'revocation';
```

A revocation row is looked up by `jti`, so this invalidates each token
individually and expires with it on the nightly `:expunge_expired` sweep
(`KilnCMS.Accounts.Token`). It also changes the rows that record spent
two-factor sign-ins, which stay single use: what makes them so is that their
`jti` has a row at all.

**Update the rows; don't delete them.** A row is also the record that a
single-use link was spent.

`restore.sh end-access` does the same for a whole database, and also revokes
API keys and expires invitations
([backups.md](backups.md#end-the-access-in-a-database-restored-another-way)).

The statement doesn't touch API keys — those are SHA-256 hashes in
`api_keys` (`KilnCMS.Accounts.ApiKey`), independent of both secrets. Revoke
those separately (or with `end-access`).

Only if the *signing secret itself* is what leaked do you need the next
section.

---

## `TOKEN_SIGNING_SECRET`

**What it signs.** Every AshAuthentication JWT, through `KilnCMS.Secrets`,
which resolves it from application config at each sign and each verify. That
is: the session token stored in the session cookie, `Authorization: Bearer`
JWTs on the API and the GraphQL socket, the 30-day remember-me cookie, magic
links, password-reset links, and new-user email confirmations.

**Dual-key transition: not possible.** Verification builds exactly one signer
from exactly one secret and tries it once. There is no second-secret fallback,
no key id in the header to select on, and `KilnCMS.Secrets` returns a single
value. A rotation is a hard cutover at the moment the new process accepts its
first request.

**What breaks, precisely:**

| Credential | Effect | User-visible recovery |
|---|---|---|
| Browser sessions | Invalid immediately; next request redirects to sign-in | Sign in again |
| Remember-me cookies (30 days) | Invalid immediately | Sign in again |
| API bearer JWTs | 401 immediately | Re-authenticate |
| **API keys** (`kiln_…`) | **Unaffected** — hashed in the database, not signed | — |
| Password-reset links in flight (3-day lifetime) | Dead | Request a new reset |
| Magic links in flight (10-minute lifetime) | Dead | Request a new link |
| Sign-in unlock links in flight (15-minute lifetime) | Dead | Request a new link from `/sign-in/unlock` |
| New-user confirmation links (3-day lifetime) | Dead | Admin re-triggers, or the user re-registers |
| Two-factor pending blobs | Unaffected by this secret — they are `Phoenix.Token`, keyed off `SECRET_KEY_BASE` | — |
| Rows in `tokens` | Left behind, unusable; swept by `:expunge_expired` at their natural expiry | — |

**Nothing stored in the database is encrypted with this secret**, so a
rotation loses no data. That is what makes it the *safe* one of the two.

### Procedure

1. **Pick the window.** Password resets and magic links in flight die. If you
   can, rotate outside business hours, or accept that anyone mid-reset must
   start over. There is no way to honor them across the cutover.
2. **Generate the new secret:**
   ```bash
   mix phx.gen.secret
   ```
   (64 bytes, base64 — the same generator `.env.example` points at.)
3. **Set `TOKEN_SIGNING_SECRET`** to the new value in the platform's
   environment (Coolify application settings; `.env.prod` on the reference
   compose stack) and record it in the password manager **before** deploying —
   a half-applied rotation you cannot reproduce is the worst state to be in.
4. **Restart the application.** Coolify: *Redeploy*. Compose:
   `docker compose -f docker-compose.prod.yml --env-file .env.prod up -d`.
   Boot `raise`s if the variable is **unset**. Note the gap: the guard is
   `System.get_env("TOKEN_SIGNING_SECRET") || raise(...)`, and
   `System.get_env/1` returns `""` for a `VAR=` entry, which is truthy in
   Elixir — so a *blank* value passes the guard and the app comes up signing
   with an empty secret. The same holds for `SECRET_KEY_BASE` and
   `DATABASE_URL`. Delete the variable rather than blanking it, and never
   leave one half-typed.
5. **Leave the token rows.** They no longer verify, and they expire on
   their own with the nightly sweep. Changing `TOKEN_SIGNING_SECRET` doesn't
   affect API keys: revoke those separately if they are part of what leaked.
6. **Verify:** sign in with a fresh browser session; confirm an old tab gets
   bounced to sign-in; request a password reset and complete it end to end.

### If the old secret leaked

Do steps 2–4 immediately; the invalidation is instantaneous and complete once
the new process is serving. Then audit the `tokens` table for the window in
which the leak was live — `subject` names the user, `created_at` the mint.

---

## `SECRET_KEY_BASE`

**What it signs and encrypts.** Six distinct things, and the third is why
this section is long:

1. **The session cookie.** Signed *and* encrypted, via
   `KilnCMSWeb.SessionCookie`. Both keys derive from `secret_key_base` through
   `Plug.Crypto.KeyGenerator`, combined with per-purpose salts.
2. **Every `Phoenix.Token` in the app, and the signed cookies.** Preview tokens
   (`KilnCMS.CMS.PreviewToken`), release-preview tokens
   (`KilnCMS.CMS.ReleasePreview`), content-password grants
   (`KilnCMS.CMS.ContentPassword`), the collaborative-editing socket token, the
   form anti-replay stamp (`KilnCMS.Forms`), the two-factor pending sign-in
   blob (`KilnCMS.Accounts.PendingSignIn`, which additionally *encrypts* with
   it), the proof that a session read its emailed enrollment code
   (`KilnCMS.Accounts.EnrolmentProof`, 30 minutes), a direct upload's
   completion token (`KilnCMS.Media.DirectUpload`, 1 hour), a backup
   download's one-minute token (`KilnCMSWeb.BackupDownloadToken`), and every
   `/api/sync` cursor and change-feed (`/api/feed`) event id
   (`KilnCMS.Firing.SyncCursor`), which never expire on their own. The
   visitor's passphrase-unlock cookie (`KilnCMSWeb.ContentLock`,
   `_kiln_unlock`), which carries content-password grants for up to 12 hours,
   is a signed cookie under the same secret. The LiveView session is signed
   with it too.
3. **Data at rest.** `KilnCMS.Keys.Vault` derives an AES-256-GCM key from
   `secret_key_base` and encrypts database-stored key material with it. This is
   the part that can lose data if the steps below are done out of order.
4. **Keyset pagination cursors** (#3272). Ash signs every `page[after]` /
   `page[before]` cursor with a key derived from `secret_key_base`. A hard
   cutover: `PREVIOUS_SECRET_KEY_BASE` does not cover it, so a client paging
   across the rotation gets an invalid-keyset error and starts again from the
   first page.
5. **Client-key digests** (#3501). `KilnCMS.Keys.ClientDigest` derives an HMAC
   key from `secret_key_base` and stores every key of `throttle_counters` (the
   sign-in, second-factor, mail and alert budgets, the credential rate limits,
   the challenge gate and the scanner guard) and of `crawler_sightings` under
   it. A hard cutover too: `PREVIOUS_SECRET_KEY_BASE` does not cover it, so
   after the rotation every budget, failed-sign-in tally, active sign-in pause
   and crawler sighting starts again in its current window, and the old rows
   lapse on their own within about six hours. See [What breaks](#what-breaks).
6. **Three more keys derived from it** (#3511). Each reads the endpoint's
   current `secret_key_base` only, so `PREVIOUS_SECRET_KEY_BASE` does not
   cover any of them:
   - the `ed` claim in a sign-in unlock link (`KilnCMS.Accounts.SignInUnlock`),
     an HMAC of the account's address. The link itself is a
     `TOKEN_SIGNING_SECRET` JWT and still verifies, but the address check
     fails, so a link mailed before the rotation is refused. It is not spent:
     it would work again under the old value;
   - the HMAC of a six-digit enrollment code emailed to a session that must
     prove its mailbox before adding a second factor
     (`KilnCMS.Accounts.EnrolmentProof`, 10 minutes);
   - the signing key of on-the-fly image transform URLs
     (`KilnCMS.Media.ImageTransform`: a `/media/:id/t/…` URL with an `s_`
     signature), **only when `KILN_IMAGE_TRANSFORM_KEY` is unset**. Unsigned
     URLs, which use no key, are not affected. Signed URLs carry no expiry, so a
     page that was rendered with one and kept (a CDN's copy, a fired artifact,
     a static export) holds a URL that answers `403` *Invalid signature.* once
     the secret changes. See [Signed image URLs](#signed-image-urls).

### When the boot log says the value is weak

Every key above derives from this one secret. AES-256 and HMAC-SHA256 keep
their strength even against a quantum computer, but only up to the entropy
the secret puts into them ([ADR 0109](decisions/0109-key-exchange-goes-hybrid-post-quantum-first-on-otps-own-crypto-and-refusing-classical-is-opt-in.md)).
A production boot therefore warns, starting `SECRET_KEY_BASE`, when the value:

- is one of the values committed in `config/dev.exs` or `config/test.exs`.
  Treat this as a leak, and follow [If the old value leaked](#if-the-old-value-leaked);
- is shorter than 64 bytes. Phoenix's cookie store refuses it, so sign-in
  fails on every request until it is replaced;
- holds less than about 256 bits for its length and characters, for example
  64 digits;
- repeats itself or uses few distinct characters.

It is a heuristic: it catches these mistakes, not every non-random value, and
it never logs the value. Boot is not refused, so you can still rotate. Generate
a replacement with `mix phx.gen.secret` (or `openssl rand -base64 48`) and
follow the [procedure](#procedure-1) below.

### Data at rest: re-encrypt before you retire the old value

These columns hold ciphertext under the current `secret_key_base`. Every one
has type `KilnCMS.Keys.Vault.Ciphertext`, `KilnCMS.Keys.Vault.EncryptedBinary`
or `KilnCMS.Keys.Vault.EncryptedString` (the same ciphertext, decrypted as it
loads) or `KilnCMS.Keys.Vault.Seal`
(encrypted with a second key made from the same secret), and that type is how the
re-encryption task finds them. A test fails the build if a new binary column
is none of these and not explained, so the list cannot fall behind the code.

| Encrypted column | Resource | What stops working if it cannot be opened | In-app recovery if the old secret is gone |
|---|---|---|---|
| `sealed_dkim_source`, `dkim_private_key_encrypted` (only a key from 1.19.0 or earlier, until you [settle it](direct-email-delivery.md#if-kiln-refuses-the-mail-key)) | `KilnCMS.Mail.Settings` | A key stored in Kiln: outbound mail is no longer DKIM-signed (direct-delivery mode), and `/editor/mail` says so. A file or variable still signs mail. Either way content is no longer signed with it (`signing_key: :dkim`) | A stored key: `/editor/mail` → *Rotate key*, then publish the new DNS TXT record. A file or variable that signs content: [accept it again](direct-email-delivery.md#if-kiln-refuses-the-mail-key) |
| `credential_encrypted` | `KilnCMS.Social.Account` | Scheduled social posts stop being published | `/editor/social`: reconnect each account and enter its credential again |
| `secret_key_encrypted`, `webhook_secret_encrypted` | `KilnCMS.Billing.Settings` | Payments and inbound payment webhooks stop | `/editor/billing`: paste the provider API key and the `whsec_…` from the provider dashboard again |
| `password_encrypted` | `KilnCMS.CMS.SiteMailRelay` (one per site that set its own relay) | That site's mail is **held**: the delivery jobs retry for ~16 hours and then give up. It is never sent through the operator's relay instead | `/editor/site-mail` on each such site: enter the relay password again |
| `client_secret_encrypted` | `KilnCMS.CMS.SiteSsoProvider` (one per site that set its own sign-in provider) | That site's single sign-on is **unavailable**: its sign-in page says so, and password and email-link sign-in carry on. It never falls back to the operator's `OIDC_*` provider | `/editor/site-sso` on each such site: enter the client secret again |
| `private_key_encrypted` | `KilnCMS.CMS.SiteVapidKey` (one per site that generated its own push key) | That site's push notifications are **held**, and its settings page stops offering a key to new devices. They are never signed with the deployment's `KILN_VAPID_*` key instead | `/editor/site-push` on each such site: *Rotate key*. Every device subscribed with the old key has to turn notifications on again |
| `api_key_encrypted` | `KilnCMS.CMS.SiteMeilisearch` (one per site that set its own search instance) | That site's indexing is **held**: the jobs retry for ~16 hours and then give up, and its search falls back to the built-in Postgres search. Its content is never sent to the operator's instance instead | `/editor/site-search` on each such site: enter the API key again (the save reindexes the site) |
| `api_key_encrypted` | `KilnCMS.CMS.SiteAiProvider` (one per site that set its own AI provider) | That site's SEO suggestions, block assist and `/api/ask` answers are **refused**: the editor says the key can't be read, and `/api/ask` answers retrieval-only with `"generation": "failed"`. They are never sent to the operator's AI provider instead | `/editor/site-ai` on each such site: enter the API key again |
| `secret_encrypted` | `KilnCMS.CMS.SiteChallengeSettings` (one per site that set its own human-verification keys) | Entries to that site's forms that ask for a check are **held** in Spam, even when the visitor completed it. They are never checked with the operator's keys instead. Sign-in is unaffected | `/editor/human-verification` on each such site: enter the secret key again, then review the held entries before Spam is pruned |
| `secret_encrypted` | `KilnCMS.CMS.WebhookEndpoint` (one per endpoint) | Outbound webhook deliveries are refused — the ledger says `"delivery failed: signing secret unreadable"` and the endpoint row reports the secret unreadable | `/editor/webhooks`: *Rotate secret* on each endpoint (the old ciphertext is never opened), then give its receiver the new secret. A Slack-format endpoint has no *Rotate secret*: **Edit** it and save its URL, which replaces an unreadable secret too |
| `url_encrypted` | `KilnCMS.CMS.WebhookEndpoint` (one per endpoint, #2794) | Kiln no longer knows where to send: deliveries are refused with `"delivery failed: endpoint URL unreadable"` (while the signing secret is unreadable too, the ledger names that first), and the endpoint row says "URL unreadable" | `/editor/webhooks`: **Edit** each endpoint and enter its URL again, from the receiver or the chat tool. Kiln has no other copy: the delivery log holds it masked. Keep the URLs somewhere outside Kiln if you could not get them back |
| `secret_access_key_encrypted` | `KilnCMS.CMS.StorageProfile` (one per bucket a site has stored files in) | That site's uploads are **refused**, and its files in that bucket can't be read, derived or deleted (downloads 404, variant jobs retry). Nothing is written to, or read from, the operator's storage instead | `/editor/site-storage` on each such site: enter the secret access key again. A profile the site has since moved away from has no form; move the site back to that bucket, re-enter the key, then move it forward again |
| `private_key_encrypted` | `KilnCMS.Federation.SiteFederation` | The site can no longer sign ActivityPub deliveries | `/editor/federation` → *Re-key*, or `mix kiln.federation rekey`. See [Re-keying the ActivityPub actor](#re-keying-the-activitypub-actor) |
| `secrets_encrypted` | `KilnCMS.Backups.DestinationConfig` (one per backup destination whose adapter has secret fields: an **S3-compatible storage** destination's access key ID and secret access key, an **SFTP server** destination's password and private key, a **WebDAV server** destination's password, or a plugin's; Kiln's own Local and Rclone destinations have none) | In-app backups stop reaching that destination: each records it failed with "credentials can't be decrypted (was SECRET_KEY_BASE changed?); re-enter them", and reads partly off-site (or fails, when it was the only destination) | Backups → **Destinations**: **Edit** the destination, enter every secret field again, **Save destination** ([backups.md](backups.md#keep-destination-credentials-outside-kiln)) |
| `users.totp_secret_encrypted`, `users.totp_pending_secret_encrypted` | `KilnCMS.Accounts.User` (one per account with an authenticator app) | The account's authenticator codes are refused, so it signs in with a recovery code or a passkey; an enrollment in progress can't be confirmed | The person turns the authenticator app off and sets it up again under **Settings → Two-factor authentication**, after signing in with a recovery code. An admin can't do it for them |
| `sealed_private_key`, `private_key_encrypted` (only a key from 1.18.1 or earlier, until you [accept it](provenance.md#if-kiln-refuses-the-stored-rsa-key)) | `KilnCMS.Provenance.Settings` (the one content-signing key `/setup` generated; absent when you mount your own) | With no key mounted, new fires are served `unsigned`. Each node logs a warning once, and the console overview tells platform admins the key can't be decrypted instead of offering to generate one. Manifests the lost key signed read *unverifiable*, because the instance no longer holds that key | None in the app: the row has no rotate action. Mount a new key (`KILN_PROVENANCE_KEY_FILE`), then fire published content again so that it is signed with it. The lost key's public half is still in the row (`public_key_pem` in `provenance_settings`), and registering it in `KILN_PROVENANCE_RETIRED_KEY_FILES` makes what it signed verify again, history anchors included. Do that only after checking the key's id against a copy kept outside the database ([how](provenance.md#register-a-public-half-from-the-database)) |
| `sealed_public_key`, `private_key_encrypted` | `KilnCMS.Provenance.SigningKey` (the ML-DSA-65 content-signing key `/setup` or a background job generated, for a manifest's second signature; most installs have one, also with a mounted RSA key) | With no ML-DSA-65 key mounted, new manifests get an RSA signature alone. If [both signatures are required](provenance.md#require-both-signatures), newly published content can't be verified, and the console overview says so. If `sealed_public_key` doesn't open, the key isn't published in `additional_keys` either, and what it signed reads *unverifiable* (`unknown_key`), although the RSA signature is valid. Each node logs a warning | **Configure → Outbound → Content signing** → *Rotate key* ([steps](provenance.md#rotate-the-generated-ml-dsa-65-key)), then fire published content again. The old key stays as a retired row that opens with nothing: *Forget* it there once the old secret is lost for good ([when](provenance.md#forget-a-retired-key)). Registering the lost key's public half instead is safe only after checking its id against a copy kept outside the database ([how](provenance.md#register-a-public-half-from-the-database)) |

A few more things are sealed under this secret but are not columns: the
subject and body of each **queued** mail job (`KilnCMS.Mail.open_args/1`,
#1843), and the event payload of each queued automation job
(`KilnCMS.Automation.DispatchWorker` and `KilnCMS.Automation.RuleWorker`,
sealed by `KilnCMS.Jobs.PrivateArgs`, #2992). `mix kiln.vault.reencrypt`
does not walk them, because a job lives at most about 16 hours. Keep
`PREVIOUS_SECRET_KEY_BASE` set for a day after the switch. A job that still
cannot be opened is canceled, never run blank: a mail job with "message could
not be opened", and the person asks for the mail again; an automation job
with "job arguments could not be opened", and that rule does not react to
that event.

**You should never need the last column.** Two pieces make the rotation
lossless:

- **A read window.** Set `PREVIOUS_SECRET_KEY_BASE` to the *old* value next to
  the new `SECRET_KEY_BASE`. `KilnCMS.Keys.Vault.decrypt/1` and `unseal/1` try the
  current secret and then the previous one. `encrypt/1` and `seal/1` write only under
  the current secret. While both are set, everything above keeps working, and anything
  written during the window is already under the new key.
- **A re-encryption task.** `mix kiln.vault.reencrypt` (in a release:
  `bin/kiln_cms eval 'KilnCMS.Release.reencrypt_vault()'`) walks every column
  above in one transaction per table, with rows locked. It decrypts each value
  with the old secret and writes it back under the current one. It sorts each
  value into one of three groups:
  - *already current*: skipped, so a second run is a no-op.
  - *re-encrypted*: moved from the old secret to the current one.
  - *unreadable*: opens under neither secret. It is reported by table, column
    and id, and **never overwritten**.

  If anything is unreadable, it exits non-zero. By default the old secret is
  `PREVIOUS_SECRET_KEY_BASE`. To name a different variable, pass
  `--old-secret-key-base-env VAR`. The secret itself is never an argument, so
  it stays out of shell history and `ps`. `--dry-run` reports without writing.
  With no old secret at all, the task still runs, as a check that everything
  opens under the current secret.

**If it goes wrong, the failure is quiet.** The decrypt helpers deliberately
return `nil` instead of raising, so that a rotated or restored deployment stops
*doing* the thing instead of crashing every request that touches it. Nothing
fails at boot and nothing sends an alert:

- **DKIM**: `KilnCMS.Mail.dkim_config/0` logs
  `"DKIM key configured but unresolvable, sending unsigned"` at `warning` and
  **sends the mail anyway**, on the explicit reasoning that losing a signature
  hurts deliverability while losing the mail loses a password reset. So mail
  keeps flowing, unsigned, and deliverability decays. `/editor/mail` says that
  the stored key can't be decrypted, and with `signing_key: :dkim` so does the Home page.
  Nothing else does, apart from the log line.
- **Social**: the provider adapter turns the `nil` into a recorded post
  failure, `"no usable access token stored"`, on every attempt.
- **Federation**: `/editor/federation` and `mix kiln.federation status` show
  the signing key as **unreadable**, and each delivery in the ledger fails with
  *"this site's signing key is unreadable"*. Before #1487 it failed with
  *"federation is not enabled"*.
- **Billing**: the provider call fails at the point of use.
- **Webhooks** (#2794): `/editor/webhooks` shows *"URL unreadable"* and the
  signing secret as unreadable, and each delivery in the ledger fails with
  *"delivery failed: signing secret unreadable"*, or *"endpoint URL
  unreadable"* once the secret is replaced. Nothing is sent. The site's admins
  are told when the first delivery runs out of retries, and again when 10 in a
  row switch the endpoint off ([auto-disable](webhooks.md#auto-disable)). After
  you restore the old secret, tick **Active** again on one that was switched
  off; if the secret is gone,
  [enter each URL again](webhooks.md#mend-an-endpoint-whose-url-is-unreadable).
- **A site's own object storage** (#1559): `/editor/site-storage` shows *"The
  saved secret access key can't be read"*, an upload is refused with
  `site_storage_unavailable` (API) or an error in the media library, and each
  refusal logs `"Refusing uploads for site …: … its storage secret could not
  be decrypted"`. The files are never written to the operator's bucket
  instead.
- **A site's own mail relay** (#1322): the one that does announce itself.
  `/editor/site-mail` shows *"The saved password can't be read"*, and every
  held delivery logs `"Holding mail for site …: … its password could not be
  decrypted"`. The mail is held, not sent through the operator's relay — but
  only a site admin who opens that page sees the banner, so on a multi-site
  deployment tell each site that set a relay.
- **A site's own push key** (#1560): `/editor/site-push` shows *"The saved
  private key can't be read"*, and each held delivery logs `"Cannot send push
  notifications: :key_unreadable"`. The subscriptions are kept, so restoring
  the old secret brings them back; rotating the key instead drops them.
- **A site's own Meilisearch instance** (#1558): `/editor/site-search` shows
  *"The saved API key can't be read"*, and every held job logs
  `"Holding Meilisearch indexing for site …: its API key could not be
  decrypted"`. Indexing is held and search falls back to the built-in
  search; nothing goes to the operator's instance. As with the relay, only a
  site admin who opens the page sees the banner.
- **A site's own AI provider** (#1557): `/editor/site-ai` shows *"The saved
  API key can't be read"*, an editor clicking *Suggest* or an assist action is
  told the same, and each refused request logs `"Refusing AI requests for
  site …: … its API key could not be decrypted"`. Nothing is sent through the
  operator's provider instead.
- **A site's own human-verification keys** (#2505):
  `/editor/human-verification` shows *"The saved secret key can't be read.
  Re-enter it."*, the **Entries** tab of each form that asks says every entry
  is held, and submissions log `"Human verification for site …: its secret key
  for … was refused by the provider, could not be read, or had just been
  changed"`. The widget is still drawn, so visitors notice nothing. The site's
  admins get one
  [security alert](human-verification.md#get-your-forms-working-again-after-the-alert),
  at the first submission that finds it.
- **Provenance** (#1929): with no key mounted, each fire stores no manifest
  and the artifact is served `unsigned`. Each node logs `Provenance: the
  generated signing key cannot be decrypted` once, and the console overview
  shows platform admins a strip with the recovery step. It has no Generate
  button: the stored key is never replaced, so a new one can't be generated
  (#3699).

`mix kiln.vault.reencrypt --dry-run` with no old secret is the one check that
covers all of them at once. It should report `0 unreadable` for every column.

> Using the `:env` or `:file` key providers
> (`KilnCMS.Keys.Providers.Env`, `KilnCMS.Keys.Providers.File`) instead of the
> `:database` one takes the DKIM and billing keys out of the vault entirely and
> makes them immune to this. The federation actor key has no such option: it
> is vault-only.

### Dual-key transition: the vault only

`KilnCMS.Keys.Vault` has the read window described above. **Nothing else in
this section does.** `Plug.Session`'s cookie store derives its keys from the
single `conn.secret_key_base` and has no notion of an old key. `Phoenix.Token`
reads one `secret_key_base` from the endpoint's config.
`PREVIOUS_SECRET_KEY_BASE` is read by the vault and by nothing else. For
everyone signed in, the rotation is still a hard cutover.

PR #1445 made the session cookie's two salts configurable
(`:session_signing_salt` / `:session_encryption_salt`) instead of literals in
`KilnCMSWeb.SessionCookie`. **It does not change this answer.** The salts are
`Application.compile_env/3` reads, compile-time because the endpoint's
`@session_options` is a module attribute. So they are set in a downstream
`config/prod.exs` and take a **rebuild**, not an env change, and they still
derive a single key from a single `secret_key_base`. What that PR gives you is
a deployment-specific salt instead of one shared by every clone of this
open-source tree. It does not give you a grace period. Changing a salt
invalidates sessions exactly as changing `secret_key_base` does, without the
vault consequences, because the vault uses its own fixed salt.

### What breaks

| | Effect |
|---|---|
| Browser sessions | Cookie undecryptable → treated as absent → everyone signed out |
| Open LiveView tabs | Socket fails to re-establish; the page redirects to sign-in |
| API bearer JWTs and API keys | **Unaffected** (signed by `TOKEN_SIGNING_SECRET` / hashed) |
| Remember-me cookies | Unaffected by this secret; still valid, so a "remembered" browser signs straight back in |
| Shared preview links, release-preview links | Dead. Re-issue from the editor |
| Content-password grants, and the visitor's unlock cookie (`_kiln_unlock`) that carries them | Dead. The cookie is treated as absent, so a visitor re-enters the passphrase of a locked page |
| Two-factor sign-ins in flight | The pending blob is undecryptable, so the user restarts sign-in |
| Sign-in unlock links in flight (15 minutes) | Refused, with the page *This link has already been used or is no longer valid.*; the security log records `sign_in_unlock_refused` with reason `account_changed`. Nothing is lost: the pause the link would lift was reset by the same rotation (the budgets row below), so the person can sign in again |
| Emailed enrollment codes and the proof they earned (10 and 30 minutes) | Refused. The person was signed out by the same rotation anyway; once signed in again, they send a new code from the set-up page |
| `/api/sync` cursors and change-feed (`/api/feed`) event ids | Dead, whatever their age. `/api/sync` answers `400 invalid_cursor`, and a feed resumed with `Last-Event-ID` gets a `reset` event with reason `invalid_cursor`. The consumer drops its stored cursor and syncs again from `initial=true`. `kiln_client` (Elixir and JS) does not do this by itself: it returns the `invalid_cursor` error to its caller |
| Keyset pagination cursors (`page[after]`, `page[before]`) | Dead; the client starts again from the first page |
| Direct uploads in progress (1 hour) | Completing one is refused with `422 invalid_upload_token`; the client uploads the file again. The staged object is removed by the cleanup job queued when the upload began |
| Backup downloads (60 seconds) | A download clicked just before the restart is refused; click it again |
| Signed image-transform URLs, when `KILN_IMAGE_TRANSFORM_KEY` is unset | Each one rendered before the rotation answers `403` *Invalid signature.* until the page that holds it is rendered again. See [Signed image URLs](#signed-image-urls) |
| Sign-in, mail and rate-limit budgets, sign-in pauses, crawler sightings | **Reset once.** Each key lands on a new row, so every budget and failed-sign-in tally starts again, an account paused for failed sign-ins can try again at once, and a DuckDuckBot address outside DuckDuckGo's list gets a new day's grace from the 404 guard. While nodes run on both values at once (a rolling restart), each key is counted on two rows instead, so a budget admits up to twice its limit per window until the last node on the old value stops, and one failed-sign-in alert window can undercount |
| DKIM / social / billing / federation key material | **Kept**, if you follow the procedure: readable through the window, then re-encrypted. Lost only if the old value is retired first |

### Signed image URLs

A signed image-transform URL (`/media/:id/t/…`, ending in an `s_` signature) may ask for any
size within the hard limits, where an unsigned one is held to the allowlist
([media-pipeline.md](media-pipeline.md#bounds)). Kiln's stock templates don't
sign any: they use the stored variants. A theme or overlay that renders
`KilnCMSWeb.MediaComponents.transform_img/1`, or calls
`KilnCMS.Media.ImageTransform.url/2`, does, server-side, with
`KILN_IMAGE_TRANSFORM_KEY` when it is set and otherwise with a key derived
from `SECRET_KEY_BASE`. A frontend signing with the SDKs always uses
`KILN_IMAGE_TRANSFORM_KEY`, because nothing else can compute the derived key.

So a rotation breaks signed URLs only when `KILN_IMAGE_TRANSFORM_KEY` is
unset and your templates sign. Then every page rendered before the restart
and kept somewhere holds URLs that now answer `403` *Invalid signature.*: a
CDN's copy of the page, a fired artifact, a static export. A request for the
page that renders it again gets working URLs. An image the CDN already
cached under the old URL keeps being served from there until it expires or
is evicted.

To keep this out of future rotations, set `KILN_IMAGE_TRANSFORM_KEY` (at
least 32 characters; `mix phx.gen.secret 32`). Setting it changes the key in
the same way a rotation does, so do it in a window of its own, or in the
restart of this rotation, and follow it with the same re-render. A key set
afterwards signs new URLs but does not make the old ones verify again.

### Procedure

1. **Decide whether you actually need this.** If the goal is "sign everyone
   out", use the SQL above instead. If the goal is "the session cookie's key
   leaked", you need this. If the goal is "a backup was exfiltrated", read
   [If the old value leaked](#if-the-old-value-leaked) first: re-encrypting
   does not protect a copy that has already been taken.
2. **Take a fresh, verified backup** and record the **old** `SECRET_KEY_BASE`
   alongside it, labeled. Without it, that dump is only a partial backup
   ([`backups.md`](backups.md#what-must-be-backed-up)).
3. **Check the starting point.** Everything should open under the current
   secret before you change anything:
   ```bash
   mix kiln.vault.reencrypt --dry-run
   # in a release:
   bin/kiln_cms rpc 'KilnCMS.Release.reencrypt_vault(dry_run: true)'
   ```
   Every column should say `0 unreadable`. If one does not, that value is
   already lost to the current secret. Recover it in the app (the last column
   of the table above) before you rotate, so you are not fixing two things at
   once.
4. **Generate the new value:**
   ```bash
   mix phx.gen.secret
   ```
5. **Set both variables:** `SECRET_KEY_BASE` to the **new** value, and
   `PREVIOUS_SECRET_KEY_BASE` to the **old** one. Record both in the password
   manager, and update the env snapshot that backups depend on. If your
   templates sign image-transform URLs and `KILN_IMAGE_TRANSFORM_KEY` is
   unset, this is the restart in which to set it too
   ([Signed image URLs](#signed-image-urls)): those URLs break either way, and
   the next rotation then leaves them alone.
6. **Restart.** Boot `raise`s on an *unset* `SECRET_KEY_BASE`, but not on a
   blank one; see the note under `TOKEN_SIGNING_SECRET` step 4. Everyone is
   signed out (see [What breaks](#what-breaks)). Mail, social, billing,
   webhooks and federation keep working, because the vault reads through the window.
   Every sign-in budget and sign-in pause starts again. On more than one
   node, a rolling restart leaves nodes on both values for a while, and each
   budget is counted on two rows until the last old node stops: up to twice
   its limit per window, often while you are responding to the incident that
   made you rotate. Keep that period short.

   Then deal with what was signed outside the app:
   - **`/api/sync` and change-feed consumers** get `400 invalid_cursor` (or a
     `reset` event) on their next request. Tell their owners to drop the
     stored cursor and sync again from `initial=true`, if their client does
     not already do so on that error.
   - **Signed image URLs**, if your templates sign them and the key was
     derived (or you set `KILN_IMAGE_TRANSFORM_KEY` in step 5): re-render
     what was kept. Re-fire every published document and wait for the sweep
     to drain, then purge the CDN, as in
     [Re-render published content after an upgrade](releasing.md#re-render-published-content-after-an-upgrade)
     (steps 4 to 6); export again if you publish a static export
     ([static-export.md](static-export.md#after-an-upgrade-that-changes-markup)).
7. **Re-encrypt:**
   ```bash
   mix kiln.vault.reencrypt --dry-run   # expect "N would re-encrypt, 0 unreadable"
   mix kiln.vault.reencrypt
   # in a release:
   bin/kiln_cms eval 'KilnCMS.Release.reencrypt_vault()'
   ```
   It is safe to run against the live deployment and safe to run twice. A
   non-zero exit means some value opened under neither secret. Those values
   are listed by id and left untouched. Stop and find out why before going on.

   If one is in `provenance_signing_keys`, the message ends with two functions.
   Use them only once the old secret is lost for good, because with it the task
   recovers the key. For the active key,
   `KilnCMS.Release.rotate_provenance_signing_key/1` puts a new one in its place.
   For a retired one, `KilnCMS.Release.forget_provenance_signing_key/1` deletes
   the row, which is otherwise reported on every run. Both take the id the task
   printed, and both are on the Content signing page too
   ([provenance.md](provenance.md#forget-a-retired-key)).
8. **Confirm nothing is left:** run the dry run once more. Every column should
   report `0 would re-encrypt, 0 unreadable`.
9. **Close the window.** Remove `PREVIOUS_SECRET_KEY_BASE` and restart. From
   now on the old value opens nothing the application stores. Keep it with the
   backups taken before step 7, which still need it.
10. **Verify** with the checklist at the end of this document.

### If the old value leaked

Re-encryption protects the data you keep. **It does not un-leak anything.**
Anyone holding the old `SECRET_KEY_BASE` and a copy of the database from before
step 7 (a backup, a staging clone, a stolen dump) can still decrypt **every
column in the table above**, and the sealed mail and automation jobs that
copy holds. With that copy they can also test guessed addresses and emails
against the HMACs it holds under the old value: the keys of the
`throttle_counters` and `crawler_sightings` rows, and the `ed` claim of each
stored sign-in unlock link. So after the procedure, rotate the secrets
themselves, not just their encryption. Go down the table; skip a row your
deployment doesn't use (a site that set no relay of its own has no relay
password to rotate):

1. **DKIM key** (`KilnCMS.Mail.Settings`): `/editor/mail` → *Rotate key*,
   then publish the new DNS TXT record.
2. **Social credentials** (`KilnCMS.Social.Account`): revoke and reissue
   each at the provider, then reconnect it in `/editor/social`.
3. **Billing** (`KilnCMS.Billing.Settings`): roll the provider's API key and
   webhook secret in the provider dashboard, then paste the new ones into
   `/editor/billing`.
4. **A site's mail relay password** (`KilnCMS.CMS.SiteMailRelay`): change it
   at the relay, then enter it in `/editor/site-mail` on that site.
5. **A site's single sign-on client secret** (`KilnCMS.CMS.SiteSsoProvider`):
   issue a new secret at the identity provider and retire the old one there,
   then enter it in `/editor/site-sso` on that site.
6. **A site's push key** (`KilnCMS.CMS.SiteVapidKey`): `/editor/site-push`
   → *Rotate key* on that site. Its subscribers have to turn notifications
   on again.
7. **A site's Meilisearch API key** (`KilnCMS.CMS.SiteMeilisearch`): create a
   new key on that Meilisearch instance and delete the old one, then enter it
   in `/editor/site-search` on that site.
8. **A site's AI provider key** (`KilnCMS.CMS.SiteAiProvider`): roll it at
   the provider, then enter it in `/editor/site-ai` on that site.
9. **A site's human-verification secret key**
   (`KilnCMS.CMS.SiteChallengeSettings`): create a new secret at the site's
   provider account and retire the old one there, then enter it in
   `/editor/human-verification` on that site.
10. **Webhook signing secrets** (`KilnCMS.CMS.WebhookEndpoint`):
    `/editor/webhooks` → *Rotate secret* on each endpoint, then give its
    receiver the new secret. **And their URLs**, where the URL is the
    credential (Slack, Teams, Discord, Zapier): regenerate it at the provider,
    then **Edit** the endpoint and save the new one. The secret of a
    Slack-format endpoint needs nothing: Slack checks no signature.
11. **A site's storage key** (`KilnCMS.CMS.StorageProfile`): create a new
    access key at the storage provider, enter it in `/editor/site-storage` on
    that site, then delete the old key at the provider.
12. **The ActivityPub actor key** (`KilnCMS.Federation.SiteFederation`):
    re-key, as described in
    [Re-keying the ActivityPub actor](#re-keying-the-activitypub-actor).
13. **Backup destination credentials** (`KilnCMS.Backups.DestinationConfig`):
    replace each S3-compatible storage destination's key and each SFTP
    destination's password or private key, as in
    [Backup destination keys](#backup-destination-keys).
14. **Authenticator app seeds** (`KilnCMS.Accounts.User`): with a seed, anyone
    who also has that person's password passes the code prompt. Ask everyone
    with an authenticator app to replace it: under **Two-factor
    authentication** in their settings, **Disable** it with a current code,
    then **Enable two-factor authentication** and scan the new code
    ([where second factors are managed](two-factor-auth.md#where-second-factors-are-managed)).
    Where a site requires a second factor and the app is their only one,
    **Disable** is not offered: they add a passkey first
    ([the last-factor rule](two-factor-auth.md#your-last-second-factor-stays-while-a-site-requires-one)).
    No one else can do it for them.
15. **The generated provenance keys** (`KilnCMS.Provenance.Settings` and
    `KilnCMS.Provenance.SigningKey`): for the RSA key, mount a
    key of your own (`KILN_PROVENANCE_KEY_FILE`) and, in the same deploy,
    revoke the generated key by listing its id
    (`SELECT key_id FROM provenance_settings;`) in
    `KILN_PROVENANCE_REVOKED_KEY_IDS`. Mounting a key alone leaves the
    generated one trusted as retired, so anything signed with it would still
    verify. Then re-fire published content (`mix kiln.refire_all`) so it is
    signed with the new key, and keep the id listed for good: removing it, or
    rolling back to a release without the variable, trusts the key again
    ([Revoke a key you no longer trust](provenance.md#revoke-a-key-you-no-longer-trust)).
    Do the same for the ML-DSA-65 key Kiln generated, before you re-fire:
    **rotate it, but only now that every node runs on the new secret.** The new
    key is sealed under the secret the server is running with, so one made
    earlier could be opened with the leaked value. Then list the old id in
    `KILN_PROVENANCE_REVOKED_KEY_IDS`, restart every node, and re-fire
    ([the steps in order](provenance.md#if-the-generated-ml-dsa-65-key-leaked)).
    If you mount an ML-DSA-65 key, the generated one can't be rotated and is
    still trusted as retired: revoke its id. Retired keys you rotated out before
    the leak had their private half erased, but the copy that leaked may be older
    than that. Revoke those ids too if it could be. Revoke both kinds: with only
    the RSA key revoked, a manifest that the ML-DSA-65 key also signed still
    verifies.
16. **Emailed links in queued mail.** A queued mail job in the copy can hold
    a password-reset or magic link, which `TOKEN_SIGNING_SECRET` signs and
    which stays valid until it expires (up to 3 days). Revoke every unused
    one with the statement in
    [Signing everyone out without rotating anything](#signing-everyone-out-without-rotating-anything).

---

## `DATABASE_URL`

Rotating the database credential is the one procedure here that **can** be done
without downtime, because Postgres can hold two valid roles at once even though
Kiln can hold one connection string.

**How Kiln uses it.** `runtime.exs` passes the URL straight to `KilnCMS.Repo`
as `url:`, together with `pool_size` (`POOL_SIZE`, default 10), the IPv6 socket
option and the TLS settings. Ecto's repo supervisor parses the URL **once at
boot** and pops it — `KilnCMS.Repo.config/0` never contains `:url` afterwards,
which is also why `KilnCMS.Backups.database_url/0` consults the environment
before rebuilding one from the Repo.

**Why you must not simply `ALTER ROLE … PASSWORD` in place.** The pool's
connections are already authenticated and keep working, so nothing appears to
break — until a connection drops. DBConnection then reconnects with the *old*
password from the already-parsed config, fails, and retries on its backoff
forever. You get a deployment that is healthy right up to the first network
blip and then degrades with no obvious cause. Same trap for the backup cron:
`scripts/backup.sh` reads its own `DATABASE_URL` from the crontab entry, so an
in-place password change breaks nightly backups silently at the next run.

**Note also:** the application's role runs migrations at boot (`bin/migrate`),
so whatever role you cut over to must be able to perform DDL on the existing
objects — not merely read and write them. Before those migrations the boot
also dumps the database with `pg_dump`, through `DATABASE_URL` unless
`BACKUP_DATABASE_URL` is set, and a dump that fails stops the boot
([The backup before migrations](deploy.md#the-backup-before-migrations)).
If `BACKUP_DATABASE_URL` points at a replica, the boot reads
`pg_control_system()` on both connections to confirm it, so grant the new
role `pg_monitor` too, or the boot is stopped.
If `BACKUP_DATABASE_URL` carries the old credential, rotate it in the same
step.

### Procedure (no outage on a multi-instance deployment; one restart on a single one)

1. **Create a second role** with the new password, as a member of the current
   one so it inherits ownership-level rights on existing objects:
   ```sql
   CREATE ROLE kiln_app_2 LOGIN PASSWORD '<new-password>';
   GRANT kiln_app TO kiln_app_2;
   ```
   Role membership is what makes the new role able to migrate objects the old
   role owns. Verify before cutting over:
   ```sql
   -- as kiln_app_2
   SELECT 1 FROM pages LIMIT 1;
   CREATE TABLE _rotation_probe (id int); DROP TABLE _rotation_probe;
   ```
2. **Update `DATABASE_URL`** to the new role in the platform environment.
   Keep the old value recorded until step 6.
3. **Update every *other* consumer of the same credential**, in the same
   change:
   - the backup crontab (`/etc/cron.d/kiln-backup`) — see
     the restore runbook in [`backups.md`](backups.md);
   - `BACKUP_DATABASE_URL`, if this deployment sets it. Without it the in-app
     backup dumps through `DATABASE_URL` (when that names the database the app
     is connected to) or a URL rebuilt from the Repo, so the restart in step 4
     moves it to the new role;
   - any staging/drill tooling that points at production for a dump
     (`PROD_DATABASE_URL` in [`staging-environments.md`](staging-environments.md)).

   In the URLs the backup tools read, write an `@` in the new password as
   `%40`: `backup.sh`, `restore.sh`, `staging.sh` and the in-app backup end
   the user and password at the first `@` before the first `/`, as libpq
   does, and hand the decoded password to `pg_dump`/`psql` as `PGPASSWORD`
   ([backups.md](backups.md#the-database-password-stays-out-of-the-pg_dump-command-line-2726)).
   Keep each one a URL: a `key=value` string that carries the password is
   refused
   ([backups.md](backups.md#which-database-url-the-backup-tools-accept-2719)).
   So is a URL with `sslpassword`: if the new role signs in with a client
   certificate, point `sslkey=` at a key file that is not encrypted, mode
   0600, rather than giving its passphrase in the URL.
4. **Restart the application** so `runtime.exs` re-evaluates. With more than
   one instance behind the proxy, restart them one at a time — the old role is
   still valid, so instances on either side of the cutover both work, and this
   is genuinely zero-downtime. On the single-instance reference deployment it
   is one Coolify *Redeploy* and a brief outage.
5. **Drain the old role's connections** once every instance is on the new one:
   ```sql
   SELECT count(*) FROM pg_stat_activity
    WHERE usename = 'kiln_app' AND datname = 'kiln_prod';
   ```
   It should reach zero on its own after the restart. If a stray session
   lingers (a psql shell, a forgotten drill), close it properly rather than
   reaching for `pg_terminate_backend` — the app's own connections are gone by
   now, so anything left is something you should identify first.
6. **Retire the old credential**, once a backup has run successfully under the
   new role. Take away its ability to log in rather than dropping it:
   ```sql
   ALTER ROLE kiln_app NOLOGIN;
   ```
   The leaked password is now useless, `kiln_app` stays the owner of every
   object, and `kiln_app_2` keeps its rights through the membership granted in
   step 1. That is the end state to aim for: an owner role that never logs in,
   and a login role you can replace again with another
   `CREATE ROLE … ; GRANT kiln_app TO …`. **Do not** `DROP ROLE kiln_app` —
   that requires reassigning every object it owns (`REASSIGN OWNED BY`), which
   is a far larger change than a credential rotation needs to be, and it takes
   the membership `kiln_app_2` depends on with it.

### If the credential leaked and you cannot wait

`ALTER ROLE kiln_app PASSWORD '<new>'` closes the leak for *new* connections
immediately, and existing pool connections keep serving. Set `DATABASE_URL` and
restart within the same maintenance action — do not leave the deployment in
that state, for the reconnect reason above. Also rotate the backup crontab's
copy in the same breath.

---

## S3 credentials (`AWS_ACCESS_KEY_ID` / `AWS_SECRET_ACCESS_KEY`)

One credential pair serves **three** consumers in this application, and all
three break together:

- **Media storage** — `KilnCMS.Storage.S3`, when `S3_BUCKET` is set. These two
  are the exception to the blank-value gap above: `runtime.exs` reads them with
  `System.fetch_env!/1`, so an **unset** variable is a boot failure rather than
  a degraded start. A blank one still gets through — as an empty credential
  that fails at the first S3 call.
- **The private bucket** for gated documents (`S3_PRIVATE_BUCKET`), read
  server-side by the same credentials.
- **The governance witness store**, when `KILN_GOVERNANCE_WITNESS_BUCKET` is
  configured.

**Off-site backups do *not* use these keys.** `BACKUP_RCLONE_REMOTE` is an
rclone remote, and its credentials are rclone's own: `rclone.conf` on the host
for cron, and `RCLONE_CONFIG_<NAME>_*` variables or a mounted `rclone.conf`
in the app's environment for in-app backups
([backups.md](backups.md#it-needs-the-client-tools-in-the-image)). An
**Rclone remote** destination on the Backups page's **Destinations** tab uses
the same rclone configuration, and an **S3-compatible storage** destination
keeps its own key pair in the database, encrypted
([backups.md](backups.md#back-up-to-s3-compatible-storage)). Rotating the
bucket credentials there is a separate change — see step 5.

**How the credentials are read.** ExAws rebuilds its config from application
environment on **every request** — there is no cached client and no long-lived
session to invalidate. So the moment the new process serves, every subsequent
S3 call uses the new key. The only reason a restart is needed is that
`runtime.exs` is the sole writer of that application environment.

**In-flight uploads.** A media upload is browser → LiveView → server temp file
→ a single server-side `PUT` at `consume_uploaded_entries` time. It is not a
browser-direct presigned upload and not a resumable multipart session, so
there is no upload that can straddle a credential change: an upload either
completes its `PUT` under the old credential before the restart, or the
LiveView is torn down by the restart and the editor re-selects the file. No
partial objects, no orphaned multipart uploads.

**Objects already stored are unaffected.** Keys are write-once UUIDs and
public objects are served from `S3_PUBLIC_BASE_URL` (a CDN or the bucket's
public endpoint), not through the application's credentials.

### Procedure (no data loss; one restart)

1. **Create a second access key** on the same identity in the provider console
   (AWS IAM: a second access key on the user; R2/B2/Wasabi: a second
   application key with the same bucket scope). Both keys are now valid — this
   is the overlap that makes the rotation safe.
2. **Confirm the new key's scope matches the old one** — at minimum
   read/write on the public bucket, plus the private bucket and the witness
   bucket if configured. A key that is narrower than the old one produces
   failures that look like application bugs.
3. **Set `AWS_ACCESS_KEY_ID` / `AWS_SECRET_ACCESS_KEY`** and restart the
   application.
4. **Verify before retiring the old key** (details in the checklist below):
   upload an image in the media library; open a gated document if
   `S3_PRIVATE_BUCKET` is set; check the governance witness wrote its next
   checkpoint if that is configured.
5. **Rotate the backup remote separately, if it points at the same account.**
   `rclone config update <remote> …` on the host, then run
   `./scripts/backup.sh all` once by hand and confirm the off-site copy
   succeeds — the script fails the run when the off-site copy fails, so a
   successful manual run is the proof. For in-app backups, change the
   remote's settings in the app's environment as well (the off-site row of
   the table below), and the key of any S3-compatible storage destination on
   the same account
   ([Backup destination keys](#backup-destination-keys), below). Then click
   **Back up now** on **Backups** (`/editor/backups`) and check that the run
   ends `Succeeded` without a **Partly off-site** badge. With more than one
   destination, a rejected key fails only that destination, and the run
   still succeeds.
6. **Delete the old access key** in the provider console. Do this only after
   step 4 and step 5 both pass; until you do, the leaked credential is still
   live.

### If the key leaked

Reverse the order: delete the compromised key in the provider console
**first**, accept that media uploads and gated-document reads fail until step 3
completes, then create the replacement and restart. A public bucket keeps
serving existing objects throughout, because that path uses no credentials.

### Backup destination keys

An **S3-compatible storage** backup destination holds its own access key ID
and secret access key, entered on the Backups page and stored encrypted under
`SECRET_KEY_BASE` (the `secrets_encrypted` row of the table under
`SECRET_KEY_BASE`). An **SFTP server** destination holds its password,
its private key, or both, the same way ([below](#an-sftp-destinations-login)),
a **WebDAV server** destination its password
([below](#a-webdav-destinations-password)), and a plugin's destination may hold secret fields too. They are not
environment variables, so a restart changes nothing.
Rotate them in the app, as a platform admin, with no restart:

1. **Create a second key** at the provider with the same bucket access as the
   old one (the permissions are in
   [Give the key only what it needs](backups.md#give-the-key-only-what-it-needs)).
2. Open **Backups** (`/editor/backups`), click the **Destinations** tab, and
   click **Edit** on the destination.
3. Enter the new **Access key ID** and **Secret access key**. The boxes are
   empty: stored secrets are never shown, and a box left blank keeps the
   stored value, so enter both.
4. Click **Save destination**. The page says "Destination saved."
   Saving checks the settings and the endpoint's DNS, not the key.
5. Click **Test** on the row. "`<name>`: the test passed (on `<node>`)."
   proves the new key can list, write, read and delete under the prefix. A
   refused key reads, for example, "the store doesn't know the access key id
   (InvalidAccessKeyId)"
   ([What can go wrong with an S3 destination](backups.md#what-can-go-wrong-with-an-s3-destination)).
6. **Delete the old key** at the provider.

If the key leaked, delete it at the provider first. Until step 4, each backup
records that destination failed and reads **Partly off-site** (or fails, when
it was the only destination); backups to the others carry on.

<a id="an-sftp-destinations-login"></a>

**An SFTP destination's login.** Rotate it the same way, as a platform
admin, with no restart:

1. On the server, add the new public key to the backup account's
   `~/.ssh/authorized_keys` (or set a new password, if the destination logs
   in with one and the old one may stay valid until step 4).
2. On **Backups → Destinations**, click **Edit** on the destination and
   paste the new **Private key** (the whole file, without a passphrase), or
   enter the new **Password**. A box left blank keeps the stored value.
3. Click **Save destination**, then **Test** on the row. "`<name>`: the
   test passed (on `<node>`)." proves the new login can write, read and
   delete under the path; a refused one reads "the server refused the
   username and credentials"
   ([What can go wrong with an SFTP destination](backups.md#what-can-go-wrong-with-an-sftp-destination)).
4. Remove the old public key from `authorized_keys`, or retire the old
   password.

The server's host key is not a secret of Kiln's: it is trusted on the row,
and a server whose host key you regenerate fails the destination until a
platform admin trusts the new one
([When the server's host key changes](backups.md#when-the-servers-host-key-changes)).

<a id="a-webdav-destinations-password"></a>

**A WebDAV destination's password.** Rotate it the same way, as a platform
admin, with no restart:

1. On the server, create a new app password for the account (on Nextcloud,
   **Personal settings → Security → Devices & sessions**), or set a new
   password if the old one may stay valid until step 4.
2. On **Backups → Destinations**, click **Edit** on the destination and
   enter the new **Password**. Left blank, it keeps the stored one.
3. Click **Save destination**, then **Test** on the row. "`<name>`: the
   test passed (on `<node>`)." proves the new password can write, read and
   delete in the folder; a refused one reads "the server refused the
   username and password (HTTP 401)"
   ([What can go wrong with a WebDAV destination](backups.md#what-can-go-wrong-with-a-webdav-destination)).
4. Revoke the old app password, or retire the old password.

The **Username** can't be changed on **Edit**: it is part of where the
destination writes. To move backups to another account, add a new
destination and delete the old one.

An **Rclone remote** destination stores no credential in Kiln: rotate it in
rclone's configuration, as the off-site row of the next table says.

### Backup encryption keys

The key new backups are encrypted to
([Encrypting backups](backups.md#encrypting-backups)). Rotating it changes
new backups only: Kiln never re-encrypts one, so **each old backup still
needs the key it was encrypted to**. The steps are in
[Change a backup encryption key](backups.md#change-a-backup-encryption-key);
the change needs a restart of every node, and of nothing else.

- **Routine rotation.** Make a new key and put it in place of the old one on
  every node and on cron's line. In recipient mode the old recipient may
  stay listed beside the new one for a while (at most 16 keys in all). In
  key mode, replace the key itself: a recipient added beside the old key
  rotates nothing. Keep the old key, off the server, until every backup
  encrypted to it has aged out, off-site copies included.
- **After a compromise.** Remove the old key or recipient at once, with no
  overlap. The backups already encrypted to it stay readable to whoever has
  the key, so take and check a new backup, then delete the old ones
  everywhere they were sent, and change the credentials of those places
  ([Backup destination keys](#backup-destination-keys)).
- **Which key a backup needs.** `bin/backup verify <stamp> --identity-file
  /path/to/old.key` checks an older backup with the key you give it. With
  the wrong one it answers `wrong_key` and names the short ids of the keys
  that open it (`--json` has the full ids, in `key_ids`).
- **A lost key can't be recovered.** The backups encrypted to it alone are
  gone; one that also went to an offline key opens with that.

---

## Every other secret `runtime.exs` reads

None of these is a boot-time `raise`, so a wrong value degrades a feature
rather than stopping the app — which also means a botched rotation here is
quiet. All of them are plain environment reads: set the new value, restart,
verify the feature.

| Secret | Rotation | Grace period | What to check afterwards |
|---|---|---|---|
| `SMTP_PASSWORD` (with `SMTP_USERNAME`) | Set and restart | Relay-side: create the second credential before removing the first | Send a test mail from `/editor/mail` |
| `OIDC_CLIENT_SECRET` | Set and restart | Most IdPs allow two active secrets — add the new one at the IdP first | Complete one SSO sign-in |
| `MEILI_MASTER_KEY` | Must match the running Meilisearch instance's key — rotate both together | None; search degrades between the two restarts | A search returns results; run `mix kiln.meili.reindex` if the index was rebuilt |
| `KILN_VAPID_PRIVATE_KEY` / `KILN_VAPID_PUBLIC_KEY` | `mix kiln.vapid.gen`, set **both** halves, restart | **None** — rotation invalidates every live push subscription; the push service answers 403 and the row is pruned | Subscribers must re-enable notifications; expect the subscription count to drop to zero |
| `KILN_PROVENANCE_PRIVATE_KEY` (or `KILN_PROVENANCE_KEY_FILE`) | Set the new key; **add the old key's public half** to `KILN_PROVENANCE_RETIRED_KEY_FILES` so previously signed anchors still verify | **Yes** — this is the one secret in the whole system with a real retired-key mechanism | `mix kiln.audit.verify` still verifies anchors signed under the old key; if it starts reporting them unsigned, the retired-key list is wrong. If you no longer trust the old key, don't register it as retired: revoke its id in `KILN_PROVENANCE_REVOKED_KEY_IDS` in the same deploy and re-fire published content (`mix kiln.refire_all`); anchors it signed then read unverifiable ([provenance.md](provenance.md#revoke-a-key-you-no-longer-trust)) |
| The file `KILN_PROVENANCE_ML_DSA_KEY_FILE` names | Add the old key's public half to `KILN_PROVENANCE_RETIRED_KEY_FILES`, then set the new file on every node and restart | **Yes**, through the same retired-key list | `GET /api/provenance/public-key` lists the new key as `active` in `additional_keys` and the old one as `retired`. If you no longer trust the old key, revoke its id instead and re-fire published content |
| The ML-DSA-65 key Kiln generated (`KilnCMS.Provenance.SigningKey`) | In the app: **Configure → Outbound → Content signing** → *Rotate key*, as a platform admin, or `KilnCMS.Release.rotate_provenance_signing_key/1` over `rpc`. No restart. Save the new public key outside the database ([steps](provenance.md#rotate-the-generated-ml-dsa-65-key)) | **Yes**: the old key stays as retired, without its private half | `additional_keys` on `GET /api/provenance/public-key` lists the new key as `active` and the old one as `retired`, within five minutes. If the old key leaked, revoke its id as well ([order](provenance.md#if-the-generated-ml-dsa-65-key-leaked)) |
| `KILN_GOVERNANCE_WITNESS_TOKEN` | Set and restart; rotate at the witness endpoint in the same window | Endpoint-dependent | The next checkpoint posts successfully |
| `UNSPLASH_ACCESS_KEY` | Set and restart | None needed — read-only, no stored state | The Unsplash tab in the media library returns results |
| `CHALLENGE_SECRET_KEY` (or the file `CHALLENGE_SECRET_KEY_FILE` names) | Create the new secret at the provider, then set it. The variable needs a restart on every node; the file is read at each verification, so replacing its contents takes effect with no restart. Rotate `CHALLENGE_SITE_KEY` with it if the provider issued a new pair (that one needs a restart) | Provider-dependent. While a node holds a secret the provider no longer accepts, every challenged sign-in, registration and form is refused (as Cloudflare and Google answer today: [details](human-verification.md#when-nothing-has-seen-the-provider-fail-yet)) | Trigger a challenge (a few failed sign-ins on one address) and complete it |
| A site's human-verification secret key (`KilnCMS.CMS.SiteChallengeSettings`) | Per-site, in the database, vault-encrypted. Create the new secret at the site's provider account, enter it in `/editor/human-verification` on that site and save. No restart | Until it is saved, once the provider no longer accepts the old one: Turnstile entries are held in Spam, and with reCAPTCHA every visitor gets the form back | Send a real entry: it carries a **Verified** badge |
| Off-site backup credentials (`RCLONE_CONFIG_<NAME>_*`, a mounted `rclone.conf`, or a connection-string `BACKUP_RCLONE_REMOTE`; also what **Rclone remote** destinations read) | Create the new key at the storage provider, set it in the app's environment (and in the cron entry, for `backup.sh`), restart, then revoke the old key. A mounted `rclone.conf` is read each time a backup starts `rclone`, so replacing it needs no restart. An S3-compatible storage destination's key is rotated in the app instead ([Backup destination keys](#backup-destination-keys)) | Yes, while both provider keys are valid | Click **Test** on each affected row of Backups → **Destinations**, then take a backup from **Backups** (`/editor/backups`): it ends `Succeeded` with no **Partly off-site** badge, and **Last in-app backup off-site** under **Where backups go** lists each destination as `ok`. A rejected key fails that destination with the rclone error beside it; it fails the run, in the **Last run failed** box, only when no destination was reached |
| Backup encryption key (`BACKUP_ENCRYPTION_KEY` or `BACKUP_ENCRYPTION_KEY_FILE`; an offline key in `BACKUP_ENCRYPTION_RECIPIENT`) | Make a new key, put it on every node and on cron's line as a new file, restart, and keep the old key as long as a backup encrypted to it is left ([Backup encryption keys](#backup-encryption-keys)) | Yes: old backups open with the old key, new ones with the new key | **Backups → Settings** shows the new short id, and `bin/backup verify` on a new backup prints an `ok decrypt` line |
| `ADMIN_PASSWORD` / `EDITOR_PASSWORD` | Seed-only; change the password in the app, not the variable | — | — |
| Webhook endpoint secrets (`KilnCMS.CMS.WebhookEndpoint`) | Per-endpoint, in the database, vault-encrypted — so they move with the rest of the vault when you re-encrypt (*Data at rest*, under `SECRET_KEY_BASE` above). *Rotate secret* at `/editor/webhooks` only to mint a *new* secret; it takes effect at once, with no overlap | Consumer-dependent — a consumer verifying signatures will reject deliveries until it has the new secret | A delivery succeeds; `consecutive_failures` stays at 0 |
| Webhook endpoint URLs (`KilnCMS.CMS.WebhookEndpoint`), where the URL is the credential | Per-endpoint, in the database, vault-encrypted (#2794), so they move with the rest of the vault too. Regenerate the URL at the provider, then **Edit** the endpoint at `/editor/webhooks`, enter the new URL and click **Save**. Do this as well when a database backup or dump from before the URLs were encrypted may have been read: it holds them in full ([which ones](backups.md#webhook-urls-in-backups-and-after-a-restore)) | Provider-dependent. Deliveries, retries included, go to the new URL from the save on | **Ping** the endpoint: the delivery succeeds, and the message arrives |
| API keys (`kiln_…`) | Create a new key at `/editor/api-keys`, hand it to the consumer, then click **Revoke** on the old one once its **Last used** date stops moving. If the old key was limited to networks, enter the same ones on the new key: they are not copied. A drafts-only (`draft_write`) key minted with a **Self-rotation** window at `/editor/api-keys` rotates itself: the service calls `POST /api/keys/rotate` with it and gets a new key limited to the same networks, and the old one is revoked in the same step | Overlap is under your control — both keys work until you revoke one. A self-rotated key has none: the old key stops working when the new one is issued | The consumer's requests still succeed |

---

## Re-keying the ActivityPub actor

**The federation actor key** is the RSA keypair
`KilnCMS.Federation.SiteFederation` mints on `:enable`. The private half is
vault-encrypted. You do **not** need to re-key for a `SECRET_KEY_BASE`
rotation: the procedure above carries the key across unchanged, and followers
never notice. Re-key when the key itself is compromised, or when it was lost
(a rotation done without the window, or a restore without the old secret).

```bash
mix kiln.federation rekey [--org-id UUID]
```

In the app, use `/editor/federation` → *Re-key*. Both are admin-only.

**What stays and what changes.** The handle, the actor id and the `keyId`
(`<origin>/actor#main-key`) stay the same. Only the PEM behind them changes.
Remote servers store the actor id and deduplicate on it, so keeping it is what
keeps your followers.

**How followers find out.** Re-keying queues an actor `Update` to every
deliverable follower (`KilnCMS.Federation.ActorUpdateWorker`). The update
carries the whole actor document with the new `publicKeyPem`. It is queued
inside the re-key transaction, so it cannot go out before `/actor` serves the
new key. It is signed with the new key, like every delivery after it.

**What followers actually do with it depends on their software:**

- A server that processes actor `Update`s replaces the key straight away.
- A server that behaves like Mastodon first fails to verify the `Update`
  against its cached key. It then re-fetches the actor document, finds the new
  key, and accepts the update. Mastodon rate-limits that re-fetch, so expect a
  short run of failed deliveries in the ledger, which clears on retry.
- A server that does neither keeps the old key. Deliveries to it keep failing
  until it re-fetches the actor for some other reason, and some never will.
  The confirmation on the button says so.

**If the key leaked**, re-key immediately, but do not assume it is contained.
Until each peer has the new key, the old one still signs traffic those peers
accept as yours. Treat it as the incident it is, and tell your followers out of
band if what the old key could sign matters.

---

## Verification checklist

Run this after **any** rotation. The items marked ● are the vault-backed ones:
they cannot be checked by looking at a settings page, because every one of
those pages renders from plaintext columns and keeps looking healthy. Each has
to be exercised.

- [ ] `GET /up` returns 200 (the app booted; no `raise` from `runtime.exs`).
- [ ] Sign in with email + password in a fresh private window.
- [ ] A published page serves publicly, and an image on it renders.
- [ ] Upload a new image in the media library (proves S3 write credentials).
- [ ] ● `mix kiln.vault.reencrypt --dry-run` (in a release,
      `bin/kiln_cms rpc 'KilnCMS.Release.reencrypt_vault(dry_run: true)'`)
      reports `0 unreadable` for every column, and, once a `SECRET_KEY_BASE`
      rotation is finished, `0 would re-encrypt`. This one check covers every
      item below at the storage level. The items below prove that each feature
      actually uses what is stored.
- [ ] ● Send a test mail and check the application log for
      `"DKIM key configured but unresolvable"`. Its **absence** is the pass —
      the mail is delivered either way, so receiving it proves nothing.
      Better still, inspect the received message for a `DKIM-Signature`
      header that verifies.
- [ ] ● Publish a post to each connected social account. "Connected" on
      `/editor/social` is not evidence; a successful post is.
- [ ] ● Exercise billing against the provider (a test call, or whatever the
      settings page offers), rather than reading the page's status.
- [ ] ● If the site federates: `/editor/federation` shows the signing key as
      readable, and a delivery is **accepted** by a remote instance, not
      merely queued.
- [ ] A password reset completes end to end (proves `TOKEN_SIGNING_SECRET`).
- [ ] Oban queues are draining in the console dashboards.
- [ ] A backup runs successfully — by hand, `./scripts/backup.sh all` — and the
      off-site copy lands. This exercises `DATABASE_URL` and the rclone remote
      together.
- [ ] The env snapshot in the password manager matches what is deployed.

## Where the values live

| Deployment | Where to set it | How to apply |
|---|---|---|
| Coolify (this project's production) | Application → Environment variables | *Redeploy* |
| `docker-compose.prod.yml` reference stack | `.env.prod` | `docker compose -f docker-compose.prod.yml --env-file .env.prod up -d` |
| Kubernetes / other orchestrator | Secret → env | Roll the deployment; instances restart one at a time |
| Backup cron | `/etc/cron.d/kiln-backup` (`DATABASE_URL`, `BACKUP_RCLONE_REMOTE`, `BACKUP_ENCRYPTION_*`) | Next scheduled run — test it by hand first |
| In-app backups and backup schedules | The app's own environment (`DATABASE_URL` or `BACKUP_DATABASE_URL`, `BACKUP_RCLONE_REMOTE`, `RCLONE_CONFIG*`, `BACKUP_ENCRYPTION_*`) | Restart the app; test with **Back up now** on `/editor/backups` |
| Backup destinations' secret fields (an S3-compatible storage destination's keys, an SFTP server destination's password or private key, a WebDAV server destination's password) | The database, entered on Backups → **Destinations** | **Save destination**, no restart; test with the row's **Test** ([Backup destination keys](#backup-destination-keys)) |
| rclone off-site remote | `rclone.conf` on the host | Next run — test with `./scripts/backup.sh all` |

Keep the password-manager snapshot as the source of truth for all of them:
without it, a restored database is only a partial backup
([`backups.md`](backups.md#what-must-be-backed-up)).
