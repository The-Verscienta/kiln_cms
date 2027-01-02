# Ephemeral staging / preview environments

Stand up a throwaway copy of your **production content** to test an upgrade, try a
migration, review a redesign, or reproduce a bug — then throw it away. The copy is
**scrubbed of personal data and outbound secrets by default**, so it is safe to run
somewhere less locked-down than production and to hand to a reviewer, once you have
checked the few things it keeps ([What the scrub keeps](#what-the-scrub-keeps)).

This is the actionable, self-host-friendly slice of the "managed cloud / hosting"
discussion ([#334](https://github.com/The-Verscienta/kiln_cms/issues/334)). A hosted
SaaS offering (billing, a control plane, multi-tenancy — [#336](https://github.com/The-Verscienta/kiln_cms/issues/336))
is a product/business decision and is **not** built here; a documented "clone prod →
ephemeral env" flow is useful to every operator regardless, so that's what this is.

## TL;DR

```bash
# One command: dump prod → restore into a throwaway DB → migrate → scrub → print how to serve
PROD_DATABASE_URL="postgres://…/kiln_prod" \
STAGING_DATABASE_URL="postgres://…/kiln_staging" \
STAGING_ADMIN_EMAIL="you@example.com" STAGING_ADMIN_PASSWORD="a-strong-password" \
  ./scripts/staging.sh up

# …point a Kiln instance at STAGING_DATABASE_URL and serve it…

# When you're done:
STAGING_DATABASE_URL="postgres://…/kiln_staging" ./scripts/staging.sh down
```

The scrub reuses the existing privacy work — the GDPR-erasure `:anonymize` action and
the retention purges documented in [`data-flows.md`](data-flows.md) — so staging data
is PII-free using the same code path production erasure uses. Nothing new decides
"what counts as personal data"; it's the one definition.

## The flow

```
 production DB                    throwaway staging DB
┌──────────────┐   pg_dump   ┌──────────────────────────┐
│  real data   │ ──────────▶ │  clone                    │
│  + PII       │             │  → migrate (catch up)     │
└──────────────┘             │  → SCRUB (this repo)      │  ← PII + secrets removed
                             │  → serve (Kiln instance)  │
                             │  → drop when done         │
                             └──────────────────────────┘
```

1. **Clone** — `pg_dump` production into a fresh, throwaway database. The dump carries
   the schema, the required extensions (`vector`, `pg_trgm`, `citext`), and the data.
2. **Migrate** — run pending migrations against the clone so it matches the image you're
   about to run (`bin/migrate`, i.e. `KilnCMS.Release.migrate` — same step prod runs at
   boot). Harmless if the clone is already current. Run it with
   `BACKUP_BEFORE_MIGRATE=false`: the clone is a copy already, and otherwise the
   release dumps it into `BACKUP_DIR` before migrating
   ([backups.md](backups.md#backups-before-risky-operations-2228)).
   `scripts/staging.sh` sets it for you.
3. **Scrub** — remove personal data and outbound secrets (below). **Do this before you
   expose the environment.**
4. **Serve** — start a Kiln instance with `DATABASE_URL` pointing at the clone. Keep
   outbound integrations off (they are off by default — see *What's already safe by default* below).
5. **Tear down** — drop the throwaway database. Nothing else persists.

## The scrub

`KilnCMS.Staging.Scrub` is the one place that turns a production clone into a
safe-to-share environment. Everything it does is a purge or a de-activation — it never
sends mail, fires a webhook, or contacts a subprocessor, and it deletes every queued job
so that nothing on the clone does so later on production's behalf.

| What | Action | Why |
|------|--------|-----|
| **User accounts** | `:anonymize` (per user) — the GDPR-erasure action (`users_anonymized`) | Emails → non-routable tombstones, names cleared, passwords scrambled, roles reset to `:viewer`, auth-event actors nulled, and every site membership demoted (tier `:viewer`, no temporary tier, no audiences), so the staging admin below, if you provision one, is the clone's only admin. The exact production erasure path (`data-flows.md`). |
| **API keys** | purged (`api_keys_purged`) | Live `kiln_*` credentials would otherwise grant API access to the staging copy (and are secrets in their own right). |
| **Auth tokens** | purged (`tokens_purged`) | Session / reset / magic-link tokens are stale in a clone and are pseudonymous PII. |
| **Webhook endpoints** | de-activated (`webhooks_deactivated`) | A clone must **never** fire deliveries at production consumers' URLs on the next publish. De-activation is data-only (no SSRF DNS re-check). |
| **Webhook URLs and signing secrets** | replaced, on every endpoint, inactive ones too (`webhook_urls_replaced`) | A webhook URL is often the credential to post to its receiver, and the secret signs as production. Each URL becomes `https://webhook-<id>.invalid/`, an address that never resolves, and each endpoint gets a new secret (#2794). |
| **Read-back targets** (the addresses under **Webhooks → Page checks**) | de-activated (`readback_targets_deactivated`) | They name production's own pages. A clone must not fetch those, nor judge them by what it publishes. |
| **Mail settings** | purged, singleton row (`mail_settings_purged`) | Drops the **encrypted DKIM private key** and server IP so staging can't sign mail as your production domain. Recreated blank on next read (`KilnCMS.Mail.ensure_settings!/0`). |
| **Site invitations** | purged (`invitations_purged`) | Each names a production address, and its link would set up an account on the clone for whoever holds the mail. |
| **Recorded search queries** | purged (`search_queries_purged`) | Query text can contain names, emails, or confidential titles ([#213/#220](data-flows.md)). |
| **Recorded 404 paths** | purged (`missed_paths_purged`) | Traffic data about the *production* site, and a path can be incidentally identifying (`/invoices/jane-doe`). See [404 capture](data-flows.md#404-capture-472). |
| **Payment credentials** | purged, singleton row (`billing_settings_purged`) | Live provider API and webhook-signing keys. Removed **first**, before anything else touches billing rows, so a clone can never act on a real payment account. |
| **Recorded payment webhooks** | purged (`billing_events_purged`) | The provider's raw event payloads carry customer emails and amounts. |
| **Backup history** | purged (`backup_runs_purged`) | Records where production's backups go (rclone destinations), who started them, and their errors. The staging host's own backups start a [history](backups.md#backup-history-2217) of their own. |
| **In-app backup schedules** | paused (`backup_schedules_disabled`) | A clone must not run production's [backup schedules](backups.md#schedule-backups-in-the-app) against the staging host's backup directory. Paused rather than deleted, so whoever runs staging can see them and resume one on the Backups page's Schedule tab or from a console (part of #2219). Every schedule's [ping URL](backups.md#ping-an-outside-check-after-each-scheduled-backup) and last ping are cleared too, paused or not, so a schedule resumed on the clone never pings production's dead-man's-switch check and makes it say production backed up (#2229); the count is still the schedules paused. |
| **Backup destinations** | purged (`backup_destinations_purged`) | The off-site places production's in-app backups go, with their encrypted credentials. A clone must not hold them, test them, or back up to (and prune) production's destinations. Deleted rather than paused (#2220). |
| **Security log** | purged (`security_events_purged`) | Raw IP addresses, user agents and email snapshots of production's sign-ins: personal data a clone must not carry. See [the security log](security-events.md#privacy-ip-addresses-erasure-and-staging). |
| **Instance security log** | purged (`instance_security_events_purged`) | The same columns for events about the installation: platform admins' addresses and IPs. See [the instance log](security-events.md#the-instance-log). |
| **Security alert dispatches** | purged (`security_alert_dispatches_purged`) | A [security alert](security-alerts.md) still to be sent would mail and notify production's admins from the clone, about production events. |
| **Paid memberships** | scrubbed (`memberships_scrubbed`) | Provider customer/subscription ids nulled, the staff note cleared and the status set to canceled, for accounts erased before the scrub too, complimentary memberships included. **Scrubbed, not deleted**: `billing_membership_events` references them, and the entitlement trail should stay referentially intact — the same audit-retention decision as content history. What must go is the live external reference. |
| **Membership tiers** | deactivated (`tiers_deactivated`) | The catalog shape keeps staging useful; the price pointer is replaced with a per-row tombstone so nothing in the clone can bill a real account. (Per-row because `provider_price_id` is `NOT NULL` with a per-org unique index.) |
| **Queued jobs** | purged, every state (`oban_jobs_purged`) | A cloned job is production's work: its args carry recipients, message bodies, form data and outbound URLs, and running it on the clone would mail, notify or call out on production's behalf. Deleted rather than canceled, because a canceled job keeps its args. Purged first, before anything else runs, and again last, for any job the scrub's own work queued. `scripts/staging.sh up` doesn't copy the rows in the first place. |
| **Newsletter subscribers** | purged (`newsletter_subscribers_purged`) | Readers' addresses and names, with live confirm and unsubscribe tokens. |
| **Newsletter segment memberships** | purged (`newsletter_segment_memberships_purged`) | Which subscriber is in which segment. Deleted before the subscribers; the segments themselves stay. |
| **Form submissions** | purged (`form_submissions_purged`) | Free-form visitor input: whatever a contact form asked for, names and addresses included. The forms and their fields stay. |
| **Files attached to form submissions** | purged (`form_files_purged`) | The rows only (part of #2263). They hold the file names visitors gave, and name files in production's private storage, which the clone must never delete. If you copied production's private media directory or bucket to staging, the files are still in the copy: delete those whose names begin with `form-`. |
| **Form notification addresses** | cleared (`form_notify_emails_cleared`) | Each form's `notify_email` is a production inbox. The form stays, with no address to mail. |
| **Mail suppression list** | purged (`suppressed_recipients_purged`) | The instance's list of addresses not to mail: recipients' addresses and nothing else. |
| **Per-site mail suppression lists** | purged (`site_suppressed_recipients_purged`) | The same, per site. |
| **Webhook delivery log** | purged (`webhook_deliveries_purged`) | Each delivery keeps its payload, and a `form.submitted` payload is the submission itself. |
| **Federation deliveries** | purged (`federation_deliveries_purged`) | Pending deliveries would post production's activities to real fediverse inboxes. |
| **Federation followers** | purged (`federation_followers_purged`) | Remote people's actor and inbox URIs. |
| **Site federation identities** | purged (`federation_sites_purged`) | Each row holds the private key that signs as the production site's actor. With it gone, the clone federates with no one. |
| **Web Push subscriptions** | purged (`push_subscriptions_purged`) | Browsers' push endpoints and keys. Anonymizing an account already deletes its subscriptions; this catches any row that step did not reach. |
| **Web Push (VAPID) keys** | purged (`vapid_keys_purged`) | Each site's push identity, production's. |
| **Social accounts** | deactivated (`social_accounts_deactivated`) | Switched off and their stored credential removed, so the clone cannot post as production. Not deleted, because deleting an account deletes its post history with it. |
| **Automation rules** | deactivated (`automation_rules_disabled`) | Every rule is switched off, and a `send_email` rule loses its `to` address, a production inbox. The rules stay so you can see them. |
| **Unfinished media processing** | cleared (`media_derivations_cleared`) | A media item still waiting for its poster, duration or variants no longer asks for them, so the clone doesn't redo production's work. The items and their files stay. An audio or video upload still held for its metadata strip also loses its storage key, so the clone can't move or delete a file it may share with production; the clone's reaper then drops the item (#3990). |
| **Comments** | scrubbed (`comment_bodies_redacted`) | Staff free text can name anyone. Each body, including one automation wrote, becomes `[removed by the staging scrub]`. The threads, their replies and their resolved state stay (#2976). |
| **Task notes** | scrubbed (`task_notes_redacted`) | The same placeholder replaces each note. A task without a note stays without one, and the task keeps its status and due date (#2976). |
| **Content consents** | scrubbed (`content_consents_cleared`) | The `grantor`, who gave the consent, and the note are cleared. The record, its kind, its date and its `reference` stay, so content cleared on production still passes the [publish gate](editorial-consent.md#the-publish-gate) on the clone (#2976). |
| **Storage profiles** (a site's own object storage) | scrubbed (`storage_credentials_scrubbed`) | Each profile's access key id becomes `scrubbed` and its encrypted secret is emptied, so nothing on the clone can write to, read through or delete from production's buckets, even with production's `SECRET_KEY_BASE`. The endpoint, bucket and public URL stay: the files production uploaded keep loading from there (#2973, [Media on a scrubbed clone](#media-on-a-scrubbed-clone)). |
| **Site storage settings** | deactivated (`site_storages_disabled`) | Each site's own object storage is switched off, so new uploads go to the staging host's storage until you give staging a bucket of its own (#2973). |
| **Content-signing key** | purged (`provenance_key_removed`) | The generated provenance key is production's signing identity. The scrub deletes it and, on every run while provenance is on, queues a job that generates the clone's own once the staging application runs it, under staging's own `SECRET_KEY_BASE`, with no one having to press anything. Staging then signs versions, anchors and manifests as itself: nothing it signs verifies against production's public key (#2974). A key **mounted** in the environment (`KILN_PROVENANCE_PRIVATE_KEY`, `KILN_PROVENANCE_KEY_FILE`) wins over the database and is out of the scrub's reach: never give the staging application production's ([Serving the clone](#serving-the-clone)). The scrub prints a warning when one resolves where it runs. |
| **ML-DSA-65 signing keys** | purged (`provenance_signing_keys_removed`) | Production's post-quantum signing identity, retired keys included, so the clone neither signs with nor publishes them (#3829). A second queued job generates the clone's own, under the same conditions as the key above. An ML-DSA-65 key **mounted** with `KILN_PROVENANCE_ML_DSA_KEY_FILE` is out of the scrub's reach: never give the staging application production's. Public halves registered with `KILN_PROVENANCE_RETIRED_KEY_FILES` are in the environment, out of the scrub's reach. |
| **Per-site mail relays** | purged (`mail_relays_purged`) | Production's relay host, username, encrypted password and From address. A site with no row falls back to the staging host's own mail configuration, as the mail settings purge does. |
| **Per-site SSO providers** | purged (`sso_providers_purged`) | Production's identity provider (issuer, client id) and its encrypted client secret. |
| **IndexNow settings** | purged (`index_now_settings_purged`) | Each site's IndexNow key is production's identity with the search engines. Without the row IndexNow is off on the clone; a site that turns it on there gets a key of its own. |
| **IndexNow queue** | purged (`index_now_pending_purged`) | Production's URLs waiting to be submitted. |
| **Per-site AI providers** | purged (`ai_providers_purged`) | Production's AI provider, base URL and encrypted API key. |
| **Per-site human-verification settings** | purged (`challenge_settings_purged`) | Production's provider account: the site key and encrypted secret key a site uses for its own forms, whose provider would refuse the staging host anyway. Without the row, a site's forms use the staging host's own `CHALLENGE_*`, or ask for nothing if it has none. |
| **Per-site Meilisearch settings** | purged (`meilisearch_sites_purged`) | Production's Meilisearch URL, index name and encrypted API key: the clone must not write into production's index. |
| **Rate-limit counters** | purged (`throttle_counters_purged`) | Keyed on client addresses and account keys from production traffic, each stored as an HMAC under a key derived from production's `SECRET_KEY_BASE` (#3501). A clone that runs its own secret can neither read them back nor match them, so they would only sit there; anyone given production's secret could test guesses against them. |
| **Crawler first sightings** | purged (`crawler_sightings_purged`) | When the 404 guard first saw a crawler claim from outside a published list (#2852), keyed on client addresses from production traffic, stored as HMACs keyed from production's `SECRET_KEY_BASE` like the rate-limit counters. |
| **Idempotency keys** | purged (`idempotent_requests_purged`) | Each row caches the response production sent, which carries whatever that response did. |
| **Backup lock** | purged (`backup_locks_purged`) | Names production's nodes and backup jobs the scrub deletes. An empty table is a free lock for the staging host's own backups. |
| **Backup node heartbeats** | purged (`backup_node_beats_purged`) | Production's node ids. |
| **Backup notices** | purged (`backup_notices_purged`) | Production's retention and held-backup warnings, naming its backup directories and destinations. The staging host's own backups report their own (#2487). |
| **Backup uploads** | purged (`backup_uploads_purged`) | Production's resumable uploads to its off-site destinations, which are purged above: a staging host must never resume or abort one of them (#2223). |
| **Backup holds** | purged (`backup_operation_holds_purged`) | Production's [backups held before an editor operation](backups.md#backups-held-before-an-editor-operation) (#2228), in production's backup directory, each with the token of its `.keep`. A clone must not hold, sweep or release production's sets. The rows are deleted directly, so no hold's `.keep` is removed, and the queued jobs that would remove one go with `oban_jobs`. |
| **Upgrade requests** | purged (`upgrade_requests_purged`) | Production's requests to be upgraded to a version ([ADR 0121](decisions/0121-a-running-kiln-only-asks-for-an-upgrade-and-an-updater-outside-it-verifies-the-signed-release-and-swaps-the-image.md)). A clone runs its own version, and an open request copied over would be claimed by the clone's own updater, if it has one. |
| **Upgrade reports** | purged (`upgrade_reports_purged`) | What production's updater reported about production's upgrades. On a clone they would describe upgrades that never happened there. |
| **Updater credentials** | purged (`updater_credentials_purged`) | The credentials production's updater presents ([ADR 0121](decisions/0121-a-running-kiln-only-asks-for-an-upgrade-and-an-updater-outside-it-verifies-the-signed-release-and-swaps-the-image.md)), stored as hashes. They are live secrets in the same way API keys are: left in place, production's updater could read and claim an upgrade request on the clone. A clone that has an updater of its own gets a credential minted for it. |
| **Media storage markers** | purged (`storage_markers_purged`) | Which volume and bucket hold production's media. A clone with a media directory of its own would refuse uploads over them ([Volume markers](media-pipeline.md#volume-markers)). |
| **A fresh staging admin** | provisioned, opt-in (`admin_provisioned`) | Because every real account is anonymized (nobody can sign in), the scrub can seed **one** known admin from `STAGING_ADMIN_EMAIL` / `STAGING_ADMIN_PASSWORD` so the environment is usable. It is the clone's only admin: every cloned site admin's membership is now `:viewer`. |

The names in parentheses are the keys of the summary map `KilnCMS.Staging.scrub!/1`
returns. The summary the scrub prints lists every one of them, sorted, with the
underscores as spaces (`oban jobs purged`), then the staging admin.

The scrub is **idempotent** — re-running it anonymizes only accounts that aren't already
anonymized and re-purges empty tables cheaply. The one exception is the content-signing
key: every run removes the key the clone has by then (its own, generated after the last
scrub) and queues a new one, so a re-scrub leaves what staging signed before it
unverifiable on staging.

### Serving the clone

The scrub cleans the database; the staging application's **environment** is yours to
keep apart from production's. Give it a fresh `SECRET_KEY_BASE`, and never copy these
from production:

- **`S3_*`**: uploads to a site without a bucket of its own would land in production's
  operator bucket ([Media on a scrubbed clone](#media-on-a-scrubbed-clone)).
- **`KILN_PROVENANCE_PRIVATE_KEY` / `KILN_PROVENANCE_KEY_FILE` /
  `KILN_PROVENANCE_ML_DSA_KEY_FILE`**: a mounted signing key
  wins over the database, so staging would sign as production whatever the scrub
  removed. Leave them unset (staging generates keys of its own, below) or mount
  staging keys. The scrub prints "Warning: a provenance signing key is mounted in this
  environment" when one resolves where it runs.
- **`BACKUP_ENCRYPTION_KEY` / `BACKUP_ENCRYPTION_KEY_FILE`**: whoever holds production's
  key can read every production backup encrypted to it. Give staging a key of its own, or
  none ([Encrypting backups](backups.md#encrypting-backups)).
- **`KILN_GOVERNANCE_WITNESS*`**: the witness publishes each governance checkpoint
  outside the database. Staging's would land in production's bucket, directory or
  endpoint, beside production's own. Leave `KILN_GOVERNANCE_WITNESS` unset (or `none`)
  on staging, or point it at a staging sink.

**Staging's signing keys.** While provenance is on, the scrub queues two jobs as its very
last step, on a re-run too: `KilnCMS.Provenance.GenerateKeyWorker` for the RSA key, and
`KilnCMS.Provenance.GenerateMlDsaKeyWorker` for the ML-DSA-65 one. The staging
application runs them from its own queue once it boots and generates keys sealed under
staging's `SECRET_KEY_BASE`. The scrub can't generate them itself: it may run with
production's `SECRET_KEY_BASE` (a release `eval` on the production host), and a key
sealed under it is one staging could never read. Each job does nothing when a key of its
kind already resolves, such as one staging mounts. The second waits up to about five
minutes for the RSA key. If the RSA job can't run, the console's overview shows the usual
"no signing key" strip, whose **Generate** button makes both keys. If only the ML-DSA-65
key is missing, the next boot queues that job again.

### Media on a scrubbed clone

Production's sites may store their media in their own buckets (`/editor/site-storage`).
The scrub leaves those buckets reachable for reading only, through their public URLs:

- **Existing media keeps loading.** Each media item stores the public URL its file was
  uploaded to, and the site's content security policy still allows that bucket's
  origin, so pages and the media library show production's images from production's
  bucket. Nothing on the clone needs a credential for that.
- **Nothing on the clone can change production's bucket.** Every operation on a file
  there (deleting it, purging the trash, regenerating variants, editing an image,
  downloading a gated document) needs the bucket's credentials, which are gone. It fails
  on the clone, with "its storage secret could not be decrypted (was SECRET_KEY_BASE
  rotated?) and must be re-entered" in the log, before it connects to the bucket. Gated
  documents in a private bucket stop downloading.
- **New uploads stay on staging.** Each site's own storage is switched off, so uploads go
  to the staging host's operator storage: the Local adapter, unless you set `S3_*` on
  staging. Never give staging production's `S3_*` values, or uploads to sites without a
  bucket of their own land in production's.
- **To give staging a bucket of its own,** open **Site storage** on the clone, enter the
  new bucket's endpoint, bucket and credentials, and switch it on. A different bucket
  becomes a new profile; the scrubbed one stays, so production's files keep loading.
  Switching the site's storage back on without changing anything refuses uploads rather
  than sending them anywhere else.

### What the scrub keeps

A scrubbed clone still holds a few things to know about before you share it:

- **Where production's media is.** Storage profiles keep their endpoint, bucket names
  and public URL, without their credentials ([Media on a scrubbed clone](#media-on-a-scrubbed-clone)).
- **What production signed.** Content history keeps the signatures production made, but
  the clone no longer holds the key that made them, so they read as unverifiable there,
  not as tampered.
- **Your environment.** The scrub can't see the staging application's variables. See
  [Serving the clone](#serving-the-clone).
- **Webhook endpoints** stay as rows, de-activated, with their events and format, but
  each has an address that never resolves and a new signing secret (#2794). To test
  deliveries, set a staging receiver's URL on one and tick **Active**. The page
  addresses approved under **Page checks** stay too, switched off, and so do the results
  production's checks recorded.
- **Form redirects (#2264).** The clone keeps each form's redirect and each
  site's list of allowed sites. A redirect to a listed site still goes to the
  **live** site, so tell testers not to enter real data there. A full address
  on a site's custom domain can go to production too, because the clone keeps
  custom domains. On such a site, so can an embed's **Continue** link, even
  for a path. On Kiln's own page, a path opens on the clone's host, unless
  the page there redirects. An old
  production address that is neither listed nor the clone's main address
  isn't used, and visitors see the success message. Before testing, change or
  clear redirects that go to live sites, and remove those sites from the list.
- **Consent references.** Comment bodies, task notes, and who granted a content
  consent are removed, but each consent keeps its `reference`: the ticket id, URL or
  document name your team typed in. Check these if your team puts names in them.
- **Other free text written by staff.** Notes in the membership history, notes on IP
  block rules, reasons on federation blocks, release descriptions, change notes in the
  version history, and an automation rule's description and templates are kept as they
  were typed. The accounts that wrote them are anonymized, but a name or
  address in the text is not.
- **Plugin tables a plugin keeps.** A plugin's `{:keep, …}` entries, and its content
  tables, stay as production had them ([Plugin tables](#plugin-tables)).

Every core table is accounted for: a test classifies each one as scrubbed (from
`KilnCMS.Staging.Scrub.dispositions/0`) or kept with a reason, so a new table cannot
reach a clone without someone deciding. A plugin's tables are held to the same rule
when the scrub runs, below.

### Plugin tables

An overlay can add tables of its own: the Ash domains a plugin lists in
`domains/0`, and any domain in `:ash_domains` that is neither the core's nor a
plugin's. The core's test cannot see those, so the scrub checks them itself, against
the database it is about to change. The rule is the core's: every table is purged,
rewritten, or kept with a reason
([ADR 0073](decisions/0073-every-table-reaching-a-staging-clone-is-scrubbed-or-kept-with-a-reason.md)).

**The plugin declares what happens to each table**, in `staging_scrub/0` on its
entry module (`kiln_plugin` 1.5):

```elixir
@impl Kiln.Plugin
def staging_scrub,
  do: [
    {:purge, MyProject.Bookings.Note},
    {:rewrite, MyProject.Bookings.Booking, set: [email: nil, name: "Scrubbed guest"]},
    {:purge, MyProject.Bookings.Booking.Version},
    {:keep, MyProject.Bookings.Venue, "opening hours, no visitors"}
  ]
```

`{:purge, Resource}` deletes every row, `{:rewrite, Resource, set: [...]}` sets each
listed attribute on every row, and `{:keep, Resource, reason}` keeps the rows as they
are. An AshPaperTrail version table is a table of its own and needs its own entry,
or its history keeps the values the rewrite cleared.
[Staging scrub](plugin-extensibility.md#staging-scrub) in the
plugin guide has the rules for each entry.

**Content is kept without an entry.** A content type's table, its version table and
a graduated join table stay, as the core's content does, unless a column name or type
looks personal (`email`, `ip`, `phone`, `user_agent`, an `inet` column, …). Such a
table must be declared.

**An undeclared table stops the scrub before it changes anything.** If one of those
tables exists in the clone and no entry names it, `mix kiln.staging.scrub` and
`KilnCMS.Release.scrub_staging/0` raise, leaving the clone as production had it:

```text
Refusing to scrub: these tables of installed plugins and of the overlay have no staging_scrub/0 entry, so the scrub cannot tell whether a production clone may keep their rows. Add {:purge, Resource}, {:rewrite, Resource, set: [...]} or {:keep, Resource, "reason"} for each to its plugin's staging_scrub/0.

  * bookings: MyProject.Bookings.Booking (table bookings)

Nothing has been changed. See c:Kiln.Plugin.staging_scrub/0 and
docs/staging-environments.md.
```

Each line names the plugin, the resource and the table. Add an entry for each to that
plugin's `staging_scrub/0`, rebuild, and run the scrub again. A table listed under
`(no plugin)` belongs to a domain no plugin claims, which nothing can declare: move
the domain into a plugin's `domains/0` and declare the table there. The same refusal,
under its own heading, comes from a declaration that cannot be used (a callback that
raises, an entry naming a core table or another plugin's resource, a rewrite of a
primary key) and from a foreign key with `ON DELETE RESTRICT` or `NO ACTION` that
would stop a purge part-way. A plugin installed but not yet migrated is fine: a table
that does not exist is skipped and counts 0.

`mix kiln.plugins.doctor` fails on a declaration that cannot be used, and only notes
an undeclared table ("note: no staging_scrub/0 entry for …"): a site that never stages
is not broken by one, but its first staging scrub will refuse.

**The plugin tables go first, in one transaction.** After every check passes, the scrub
purges and rewrites the plugin tables, in the order the plugins are registered and
then the order of their entries, before it touches any core table. A constraint the
checks could not see (a `CHECK`, an expression index, a trigger) rolls back every
plugin table, with no core row changed yet.

**The summary lists each one after the core's counts**, as the plugin's `name/0` and
the table, with the number of rows purged or rewritten. Kept tables are not listed:

```text
  webhooks deactivated:                   0
  bookings plugin, booking_notes:         12
  bookings plugin, bookings:              40
  bookings plugin, bookings_versions:     97
```

A table outside `public` is listed with its schema (`crm.users`).

Tables an overlay creates with a raw migration, with no Ash resource, are not seen:
the scrub finds plugin tables through their resources. Check those yourself before
sharing a clone.

> **The scrub never contacts a payment provider.** Erasing a member cancels their
> membership *locally* only, precisely so this path — which runs over a clone of
> production — can never terminate a real customer's billing. The corollary is
> that erasing a real member in **production** doesn't cancel their subscription
> either; do that in the provider's dashboard. See
> *Erasure (GDPR Art. 17) — anonymization* in [data flows](data-flows.md).

> **If the scrub stops while anonymizing accounts,** one account's erasure failed.
> The log line before the error (`billing anonymize_membership failed for org <id>`,
> for example) names the step and the site. The clone is only partly scrubbed: do not
> share it. Fix the cause and run the scrub again; accounts already anonymized are
> skipped.

### Preview tokens need no scrub

Draft-preview tokens are **stateless** (signed with `Phoenix.Token`, no DB rows) and
short-lived (15 min). A production-signed token can't verify in staging anyway, because
staging runs with a **different `SECRET_KEY_BASE`** — which also invalidates every
production session cookie the clone carried. Generate a fresh `SECRET_KEY_BASE` for
staging (the recipe below does).

### Scrub with the key staging will use

Run the scrub with the **same** `SECRET_KEY_BASE` the staging application will use. The
scrub encrypts each webhook endpoint's new URL and signing secret under the key it runs
with (#2794). If the application has another one, **Webhooks** on the clone shows both as
unreadable and every delivery there is refused, a **Ping** included. Nothing leaks, and
the rest of the clone works. To mend it, run the scrub again with the application's key:
it replaces every URL and secret that does not open.

**A second scrub also undoes your test setup.** It switches every endpoint off again, and
an endpoint you pointed at a staging receiver gets its `.invalid` address and a new
secret back. An endpoint that still has that address, readable under this key, is left
alone.

This matters most where the scrub runs inside production's container or on its host,
whose environment holds production's `SECRET_KEY_BASE`: set staging's for that command.

### Migrate an older clone before you scrub it

The scrub works on the tables of the release it comes from. A clone or restored backup
from an earlier release has to be migrated first, or the scrub can stop at a column that
isn't there yet, such as `webhook_endpoints.url_encrypted` (#2794), with the clone only
partly scrubbed. `staging.sh up` migrates before it scrubs. `staging.sh scrub` doesn't:
run the migrations yourself first, with the same variables as the scrub:

```bash
# From a checkout:
MIX_ENV=prod DATABASE_URL="$STAGING_DATABASE_URL" mix ecto.migrate

# Or from a release. The clone is a copy, so it needs no backup of its own:
DATABASE_URL="$STAGING_DATABASE_URL" BACKUP_BEFORE_MIGRATE=false /app/bin/migrate
```

If a scrub did stop part-way, migrate and run it again: it does what is left.

## Running the scrub

The scrub core (`KilnCMS.Staging.scrub!/1`) is callable three ways, so it works from a
checkout and from a production-style OTP release (which has no Mix). Paths 1 and 2 scrub
a clone that is not serving yet; path 3 is only for re-scrubbing a node that is already a
scrubbed clone.

```bash
# The key the staging application will run with, too. Generate it once and keep it:
#   openssl rand -base64 48
export STAGING_SECRET_KEY_BASE='…'

# 1. Mix, from a checkout. MIX_ENV=prod is required (see below):
MIX_ENV=prod \
DATABASE_URL="$STAGING_DATABASE_URL" \
SECRET_KEY_BASE="$STAGING_SECRET_KEY_BASE" \
TOKEN_SIGNING_SECRET="$(openssl rand -base64 48)" \
  mix kiln.staging.scrub --yes \
    --admin-email you@example.com --admin-password 'a-strong-password'

# 2. Release, before serving — eval starts the repo itself (like bin/migrate):
DATABASE_URL="$STAGING_DATABASE_URL" \
SECRET_KEY_BASE="$STAGING_SECRET_KEY_BASE" \
KILN_STAGING_SCRUB=confirm \
STAGING_ADMIN_EMAIL=you@example.com STAGING_ADMIN_PASSWORD='a-strong-password' \
  /app/bin/kiln_cms eval 'KilnCMS.Release.scrub_staging()'

# 3. Release, re-scrubbing a running node that is already a scrubbed clone:
/app/bin/kiln_cms rpc 'KilnCMS.Staging.scrub!(confirm?: true, allow_live?: true, admin_email: "you@example.com", admin_password: "…")'
```

`scripts/staging.sh` uses path **1** by default (`KILN_BIN=mix`), and path **2** when
`KILN_BIN` names a release's `bin/kiln_cms`.

**Path 1 reads `DATABASE_URL` only under `MIX_ENV=prod`.** The dev configuration
hard-codes the `kiln_cms_dev` database, so under any other `MIX_ENV` Mix would target
your dev database instead of the clone. Both guard against it (#2977):
`mix kiln.staging.scrub` refuses, before it starts the application, when `DATABASE_URL`
names a different server (host and port; `localhost`, `127.0.0.1` and `::1` count as
one) or database from the one the repo is configured for, and `scripts/staging.sh` runs
Mix with `MIX_ENV=prod` when `MIX_ENV` is unset and refuses any other value before it
creates or copies anything. A prod boot also needs the variables it always requires,
`SECRET_KEY_BASE` and `TOKEN_SIGNING_SECRET` among them
([environment-variables.md](environment-variables.md)). The prod config connects over
TLS unless `DATABASE_SSL=false`: set that for a local Postgres without TLS. The task starts the
application with Oban inert (`KilnCMS.Staging.inert_oban_config/1`: no queue runs a job
and no Oban plugin runs) and the backup heartbeat off, so no job cloned from production
can run before the scrub deletes it. Path 2 starts the repo alone, with no Oban at all.

**Path 3 refuses a node whose Oban runs jobs** unless you pass `allow_live?: true`. A
serving node's queues could execute the clone's copy of production's jobs (mail,
webhooks, federation deliveries) before the scrub deletes them, so on a fresh clone use
path 1 or 2. With `allow_live?: true`, the scrub first pauses every queue on every node
of the cluster and prints "Oban is live on this node: every queue is now paused.
Restart the application after the scrub, on every node, to resume them and to drop
production's signing key from each node's cache." The queues stay paused until you do:
restart the staging application, on every node, once the scrub finishes. The signer
caches its key in each node's memory, and the scrub can only clear the cache of the node
it runs on, so another node keeps signing with the old key until it restarts. The
[plugin table check](#plugin-tables) runs before the pause, so a scrub refused for an
undeclared table leaves a live node's queues running. A node counts as live in any
Oban `testing` mode but `:manual`, `:inline` included.

### Safety guards

The scrub is destructive by design, so it refuses to run unless you clearly mean it —
the guards exist so a mistyped `DATABASE_URL` can't scrub production:

- **Explicit confirmation is required** — `--yes` (Mix) or `KILN_STAGING_SCRUB=confirm`
  (release). Without it the task prints the target and stops.
- **The target database name must look ephemeral** — it must contain `staging`,
  `preview`, `ephemeral`, `tmp`, or `scratch`. Override a deliberately-named clone with
  `--force` / `KILN_STAGING_FORCE=true`, but the name check is your seat-belt.
  `scripts/staging.sh up` and `down` run the same check before they create or drop
  anything, and `KILN_STAGING_FORCE` overrides it there too
  ([below](#what-up-and-down-check-before-they-create-or-drop)).
- **The target is always printed first** (`database@host`) so you can see what you're
  about to scrub before it happens.
- **A node whose Oban queues are running is refused** (path 3 without
  `allow_live?: true`), with "Refusing to scrub from a node whose Oban queues are
  running." Run the scrub before serving instead (path 1 or 2).

## `scripts/staging.sh` — the one-command recipe

`scripts/staging.sh` is a thin, dependency-light wrapper around `pg_dump` / `psql` and
the scrub (path 1 or 2 above). It is deliberately plain shell so it works the same on a
laptop and on the production VPS.

```bash
./scripts/staging.sh up      # dump PROD_DATABASE_URL → create+restore STAGING_DATABASE_URL → migrate → scrub
./scripts/staging.sh scrub   # (re)run just the scrub against STAGING_DATABASE_URL
./scripts/staging.sh down    # DROP the staging database
```

`up` reads:

| Variable | Required | Purpose |
|----------|----------|---------|
| `PROD_DATABASE_URL` | yes (`up`) | Source to `pg_dump`. Read-only; the script never writes to it. |
| `STAGING_DATABASE_URL` | yes | Throwaway target. Its **name must look ephemeral** (see guards). For `up` and `down`, a URL with the database in its path ([below](#what-up-and-down-check-before-they-create-or-drop)). |
| `KILN_STAGING_FORCE` | no | `true`, `1`, `yes` or `on`: `up` and `down` accept a database whose name doesn't look ephemeral, and the scrub `up` runs inherits it. For a deliberately named clone only. |
| `STAGING_ADMIN_EMAIL` / `STAGING_ADMIN_PASSWORD` | recommended | Seed one usable admin; without them you can't sign in to staging. |
| `KILN_BIN` | no (default `mix`) | How to run migrate + scrub: `mix` for a checkout, or a release bin path like `/app/bin/kiln_cms` in Docker. With `mix`, also export the variables a prod boot needs (see [Running the scrub](#running-the-scrub)). |
| `MIX_ENV` | no | With `KILN_BIN=mix`: leave it unset (the script runs Mix with `prod`) or set `prod`. Any other value is refused before anything runs, because only the prod configuration reads `DATABASE_URL`. Ignored with a release `KILN_BIN`. |
| `SECRET_KEY_BASE` / `TOKEN_SIGNING_SECRET` | with `KILN_BIN=mix` | What every prod boot needs: fresh values, never production's. Give the staging application the same `SECRET_KEY_BASE` ([why](#scrub-with-the-key-staging-will-use)); with a release `KILN_BIN`, set it for the script too. Checked before anything is created or copied, and so is the rest of the prod configuration (`mix run --no-start`). |
| `DATABASE_SSL` | no | Reaches migrate and scrub, not `pg_dump`/`psql`. The prod configuration connects over TLS unless it is `false`: set `DATABASE_SSL=false` for a local Postgres without TLS. |

Both URLs may be `postgres://`, `postgresql://` or `ecto://`. The script gives
each password only to its own `pg_dump` or `psql`, as `PGPASSWORD`, never as an
argument. Its closing `DATABASE_URL=` line, which says "password not shown",
leaves the password out: put it back, or export `PGPASSWORD`, before you use
that line
([backups.md](backups.md#the-database-password-stays-out-of-the-pg_dump-command-line-2726)).
For the tools, `ssl=false` in either URL becomes `sslmode=disable` and Ecto's
`pool_size`, `timeout` and `idle_interval` are left out, while the line it
prints and the URL it hands to migrate and scrub keep your query as written. A
`key=value` string with a password, or a URL with `sslpassword` (a client
key's passphrase, which libpq can only read from the command line), is refused
before anything runs
([backups.md](backups.md#which-database-url-the-backup-tools-accept-2719)).
`pg_dump` and `psql` do not read `DATABASE_SSL`: to require TLS for the copy, put
`sslmode=require` (or `verify-full`) in the URL.

If migrate or the scrub fails after `up` has copied production, the clone holds
production's data unscrubbed. The script says so ("holds UNSCRUBBED production data")
and drops the database on the URL's server, as `down` does, or, if it can't, prints
both errors and tells you to drop it yourself. A failed
`scrub` against an existing clone is reported the same way but not dropped: treat that
clone as unscrubbed until a scrub succeeds.

`up` dumps production with `--exclude-table-data=oban_jobs`: the clone gets the job
table but none of production's queued jobs. The scrub purges the table anyway, for a
clone made some other way, such as a restored backup.

The script never sets `KILN_STAGING_FORCE`. It reads it, for `up` and `down`, only
when you export it yourself; see the next section.

### What `up` and `down` check before they create or drop

`down` drops a database and `up` creates one and copies production into it, so
both check what `STAGING_DATABASE_URL` names before they touch anything:

1. **It must be a URL whose path names the database:** `postgres://`,
   `postgresql://` or `ecto://`, as in `postgres://stage@stage-db/kiln_staging`.
   A `key=value` string (`host=… dbname=…`) or a bare database name is refused,
   because the script can't check which database it names. So is a URL with no
   database in its path, and one with `dbname` in its query, which libpq would
   connect to instead of the path's database.
2. **The name must look ephemeral:** it contains `staging`, `preview`,
   `ephemeral`, `tmp` or `scratch`, in any case, read percent-decoded as libpq
   reads it (`kiln%5Fpreview` is `kiln_preview`). It's the same list the scrub
   checks.
3. **`KILN_STAGING_FORCE` overrides the name check only.** Spelled `true`, `1`,
   `yes` or `on` (any case, surrounding spaces ignored), the script prints
   `KILN_STAGING_FORCE is on: accepting <name>, whose name does not look like a
   throwaway clone` and goes on. It does not override step 1. Exported for
   `up`, it also reaches the scrub `up` runs, which skips its own name check.

`createdb` and `dropdb` then run against **the server in the URL**: its host,
port, user and TLS settings, never libpq's default server (`PGHOST`, the local
socket). They connect to that server's `postgres` database and, if that fails,
to `template1`. The password reaches them as `PGPASSWORD`, never on the command
line. If `up`'s `createdb` fails both ways, `up` prints both errors and carries
on, assuming the database exists. If `down`'s `dropdb` fails both ways, `down`
stops and prints both errors.

A refusal ends with `Nothing was dropped` (`down`) or `Nothing was created or
copied` (`up`). The messages you can hit:

- `STAGING_DATABASE_URL names kiln_prod, which does not look like a throwaway
  clone`: rename the database, or, if it really is a clone, re-run with
  `KILN_STAGING_FORCE=true`.
- `STAGING_DATABASE_URL must be a postgres://, postgresql:// or ecto:// URL
  whose path names the database`: you passed a `key=value` string or a bare
  name. Write it as a URL.
- `STAGING_DATABASE_URL names no database`: put the database in the path.
- `STAGING_DATABASE_URL sets dbname in its query, which overrides the database
  in its path`: remove `dbname` from the query and name the database in the
  path.
- `STAGING_DATABASE_URL has a host in [ ] that libpq cannot read`: the `[`
  has no closing `]`, nothing inside, or something other than `:port`, `/`,
  `?` or `,` after it. Write an IPv6 address as `[::1]` or `[::1]:5432`.
- `STAGING_DATABASE_URL has a # after its host`: libpq reads `kiln_prod#staging`
  as the database name, but Ecto reads `kiln_prod` and drops the rest, so the
  migration would run against a different database than the copy. Use a
  database name without `#`.
- `could not drop <name> on the server in STAGING_DATABASE_URL`, followed by
  a `through postgres:` and a `through template1:` line: `down` couldn't
  connect or wasn't allowed to drop. The URL's user needs to own the database
  (or be a superuser) and to be able to connect to `postgres` or `template1`.

Before this check (#2722), `down` ran `dropdb <name>` against libpq's default
server, whatever host the URL named, and checked no name. If you relied on
that, for example a URL naming a remote host while you meant the local one,
`down` now drops on the URL's server instead.

## Docker / Coolify recipe

Production here is a **manual Coolify _Redeploy_** on a VPS ([`deploy.md`](deploy.md)).
The lean-ops way to get a staging box is to run the **same image** against a separate,
scrubbed database — no new build, no new service definition:

1. **Create a throwaway DB.** On the same Postgres (or a scratch container from
   [`docker-compose.yml`](../docker-compose.yml)):
   ```bash
   createdb -h "$PGHOST" -U "$PGUSER" kiln_staging
   ```
2. **Clone + migrate + scrub** with the release image already on the host:
   ```bash
   # Dump prod (without its queued jobs) and restore into the throwaway DB
   pg_dump --no-owner --no-privileges --exclude-table-data=oban_jobs \
     "$PROD_DATABASE_URL" | psql "$STAGING_DATABASE_URL"

   # One key for both runs and for the staging application in step 3: keep it
   STAGING_SECRET_KEY_BASE="$(openssl rand -base64 48)"

   # Run the same image, pointed at the clone, to migrate then scrub — nothing served yet
   docker run --rm \
     -e DATABASE_URL="$STAGING_DATABASE_URL" \
     -e SECRET_KEY_BASE="$STAGING_SECRET_KEY_BASE" \
     -e BACKUP_BEFORE_MIGRATE=false \
     your-kiln-image /app/bin/migrate

   docker run --rm \
     -e DATABASE_URL="$STAGING_DATABASE_URL" \
     -e SECRET_KEY_BASE="$STAGING_SECRET_KEY_BASE" \
     -e KILN_STAGING_SCRUB=confirm \
     -e STAGING_ADMIN_EMAIL="you@example.com" \
     -e STAGING_ADMIN_PASSWORD="a-strong-password" \
     your-kiln-image /app/bin/kiln_cms eval 'KilnCMS.Release.scrub_staging()'
   ```
   Run by hand like this, `pg_dump` and `psql` need `postgres://` URLs (they
   read `ecto://` as a database name), and a password in the URL is visible in
   `ps` while they run. Leave the passwords out of the URLs and give each
   command its own (`PGPASSWORD=… pg_dump … | PGPASSWORD=… psql …`), or use
   `staging.sh up`, which does both for you.
3. **Serve it.** In Coolify, add a second application (or a second resource) from the
   **same image/repo** whose only differences are:
   - `DATABASE_URL` → the staging clone,
   - `SECRET_KEY_BASE` → the `STAGING_SECRET_KEY_BASE` of step 2, never production's
     ([why the same one](#scrub-with-the-key-staging-will-use)),
   - a staging hostname,
   - **`KILN_ENV_LABEL=staging`** (and optionally `KILN_ENV_COLOR`) — see below,
   - outbound integrations left **off** (default): no `MAIL_MODE`, `KilnCMS.Search.Meilisearch`
     `enabled: false`, `KilnCMS.Storage.Local`,
   - **none** of production's `S3_*`, `KILN_PROVENANCE_PRIVATE_KEY` /
     `KILN_PROVENANCE_KEY_FILE` / `KILN_PROVENANCE_ML_DSA_KEY_FILE` or
     `KILN_GOVERNANCE_WITNESS*` (see
     [Serving the clone](#serving-the-clone)).
   - **not** production's backup settings: leave `BACKUP_RCLONE_REMOTE` and any
     `RCLONE_CONFIG*` variables unset (or point them at a staging remote), and give
     the clone its own `BACKUP_DIR`, or set `BACKUP_ENABLED=false`. A backup taken on
     the clone would otherwise land beside production's under the same file names.
     The scrub has already paused the clone's in-app backup schedules; resume one on
     the **Schedule** tab of **Backups** only once these are set.
     ([deploy-staging.md](deploy-staging.md#3-stand-up-a-staging-environment)
     has the checklist.)
   - optionally set the crawler to noindex via your reverse proxy.
4. **Tear down.** Stop/delete the staging application and drop the clone:
   `STAGING_DATABASE_URL="postgres://…/kiln_staging" ./scripts/staging.sh down`,
   or `dropdb` with the same `-h`/`-U` you used for `createdb`.

Because it's the same image, "upgrade staging" is just redeploying it — the exact
rehearsal for the production Redeploy.

## Label the clone

A scrub removes the personal data; it does not change how the console **looks**.
The clone keeps production's content, its branding and its logo, so the two
consoles are byte-for-byte identical — which is exactly the setup for someone
publishing to the wrong one.

Set `KILN_ENV_LABEL` on the staging application (#469) and every console page
gets a strip across the top naming it:

```bash
KILN_ENV_LABEL=staging
KILN_ENV_COLOR=warning   # or error, info, success — a tone name, never a hex
```

**Leave both unset in production.** No label means no strip: production is the
environment you recognize by the *absence* of a warning, and nothing has to be
configured for that to hold. See
[`environment-variables.md`](environment-variables.md#environment-indicator).

`scripts/staging.sh up` and the scrub both print this as a closing reminder.
Neither can *set* the variable: the scrub runs as a throwaway process against a
remote `DATABASE_URL`, not inside the application that will serve the clone, so
it has no way to read or write that application's environment.

## What's already safe by default

Staging inherits Kiln's low-ops, privacy-first posture, so the scrub only has to close
the gaps the *data* carries — the *config* is already inert:

- **No third-party scripts** on delivered pages — nothing to point away from prod.
- **Mail is off unless `MAIL_MODE` is set**; Meilisearch and S3 are opt-in and default
  to `enabled: false` / local storage. A staging env that simply doesn't set them talks
  to no subprocessor — except for the checks Kiln makes by default. The upstream
  **update check** is on by default, so an admin opening `/editor/system` makes
  an anonymous request to kilncms.dev, or to api.github.com if that fails (no
  instance data, see [data-flows.md](data-flows.md)). Set
  `KILN_UPDATE_CHECK=false` on the staging env if that request is unwelcome.
  A second exception runs on a schedule: crawler verification fetches Google's,
  Bing's, Apple's and DuckDuckGo's published crawler IP lists every 6 hours
  (#2586), sending nothing about the instance. A staging env that search
  engines do not crawl gains nothing from them, so set
  `KILN_CRAWLER_RANGES=false` there unless you are testing crawler
  verification itself, or the staging firewall does not allow those hosts
  (blocked, it only logs a warning per engine). See
  [bot-budgets.md](bot-budgets.md#published-ip-ranges).
  The others are on by default too. Registering, changing or resetting a
  password on the clone sends a five-character fragment of its hash to Have I
  Been Pwned; the scrub's own staging admin is not checked, and
  `BREACHED_PASSWORD_CHECK=false` stops it. With a plugin from Hex, an admin
  opening `/editor/system` asks hex.pm about it, which `KILN_UPDATE_CHECK=false`
  stops while `KILN_PLUGIN_HEALTH_CHECK` is unset. Crawler verification asks
  the node's DNS resolver about clients claiming to be search engines
  (`KILN_CRAWLER_VERIFICATION=false` stops it and the list fetches).
  [data-flows.md](data-flows.md#optional-subprocessors) lists every call a
  default install makes and the variable that stops each.
- **Keys and credentials kept in the database are sealed with `SECRET_KEY_BASE`.**
  `SECRET_KEY_BASE`, `DATABASE_URL`, and any key `KilnCMS.Keys` reads from an
  environment variable or a file come from the environment, so a fresh set of staging
  env vars is a clean break from production. These, when kept in the database, are
  encrypted by `KilnCMS.Keys.Vault` under a key derived from `SECRET_KEY_BASE`: the DKIM
  private key and the payment provider's API and webhook keys, each site's mail relay
  password, SSO client secret, storage secret key, AI provider and Meilisearch API keys,
  human-verification secret key, and push (VAPID) private key, webhook URLs and signing
  secrets,
  each site's ActivityPub key,
  the instance's content-signing keys (provenance), social account credentials, and
  every account's authenticator-app (TOTP) secret. A
  clone with its own `SECRET_KEY_BASE` cannot decrypt any of them, as long as
  `PREVIOUS_SECRET_KEY_BASE` is not production's: leave it unset on staging. The scrub
  also deletes the DKIM key, the billing keys (before anything else), each site's
  ActivityPub key, VAPID keys, mail relay, SSO and AI provider and Meilisearch settings,
  human-verification settings,
  each site's storage credentials, the generated content-signing keys, and social account
  credentials outright, replaces every webhook URL and signing secret, and clears every account's authenticator
  app, recovery codes and passkeys as it anonymizes the account (`KilnCMS.Accounts.Changes.AnonymizeUser`).
- **A distinct `SECRET_KEY_BASE`** invalidates every cloned session cookie and every
  production-signed preview token automatically.

## Cross-references

- [`deploy-staging.md`](deploy-staging.md) — the deploy + operator checklist for this
  feature (prerequisites, guards, teardown, rollback).
- [`data-flows.md`](data-flows.md) — the authoritative map of what personal data Kiln
  holds and the `:anonymize` erasure action the scrub reuses.
- [`deploy.md`](deploy.md) — the canonical deploy guide; the production posture this
  recipe mirrors.
- [`demo-mode.md`](demo-mode.md) — the other destructive, guarded operation: a public
  demo that resets to a golden snapshot on a schedule. Same sentinel convention
  (`KILN_DEMO_RESET=confirm`), but its name checks have no override.
