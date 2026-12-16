# KilnCMS Unreleased — full release notes

The long-form entries behind the Unreleased section of
[CHANGELOG.md](../../CHANGELOG.md), as they were written when each change
merged. `CHANGELOG.md` carries the one-line summary of each; this file
carries the reasoning.

## Upgrade notes

<a id="yearly-byday-ordinal-rollback"></a>

- **Rolling back past this release turns a yearly rule with a BYDAY ordinal beyond ±5 into a one-off event (#2863).** Until now the parser bounded every BYDAY ordinal to ±1..5, on purpose: `KilnCMS.CMS.FieldTypes.Recurrence.rule/1` answers `nil` for a rule it can't parse, so a rule saved under a wider parser silently becomes a single event on a release rolled back to a narrower one. This release widens the bound for `FREQ=YEARLY` without `BYMONTH` to ±1..53, so a rule such as `FREQ=YEARLY;BYDAY=20MO` saved now is unreadable to 1.15.x and older.
  - **What to do before rolling back.** Look for events whose rule has a yearly ordinal above 5 or below -5 and either accept that they show once, or change the rule first.
  - **Engine version.** `KilnCMS.Events.Recurrence.engine_version/0` goes from 3 to 4, so the first boot queues the occurrence backfill. Every rule that parsed before expands exactly as it did (the golden corpus checksum without the new rows is unchanged), so the backfill rewrites nothing.
  - No migration.


<a id="sftp-possible-overlap-ignores-case"></a>

- **Two SFTP destinations whose paths nest only when case is ignored no longer both prune (#3426).** Retention's "possible overlap" between SFTP destinations on any host, port or login now compares the paths case-folded (`:string.casefold/1`, so `Straße` and `STRASSE` fold alike), because many NAS shares and macOS servers treat `/Backups` and `/backups` as one folder. A pair such as `/Backups` on one server and `/backups/kiln` on another was pruned on both before; now each row shows **Not pruned:** "another SFTP destination uses a folder inside or around this one's …".
  - **Who is affected.** Installs with two or more SFTP destinations with retention on, on different hosts, ports or logins, whose paths nest only when case is ignored. Pairs whose paths nest exactly were already blocked.
  - **What to do.** If the two are different servers, make sure both trust host keys of the same type, then press **Test** on both rows ([Let two SFTP destinations on different servers both prune](../backups.md#let-two-sftp-destinations-on-different-servers-both-prune)). Otherwise rename one folder so neither path is inside the other. Until then nothing is deleted on either; backups are still sent.
  - **Unchanged.** The exact overlap that refuses a save (same host, port and login, one path inside the other) still compares paths exactly.
  - **Rolling back.** Safe: an older release compares exactly again.

<a id="sftp-distinct-server-proof-upgrade"></a>

- **Two nested SFTP destinations proven to be different servers may need a Test on both rows after the upgrade (#3427).** The migration `backup_destination_test_fingerprint` adds two nullable columns to `backup_destinations`, `last_test_fingerprint` and `host_key_refused_at`, with no backfill. A pair proven distinct by an earlier release keeps pruning only if each row's last passing Test was recorded more than 30 seconds (one Test timeout) after the later of the two trusts: a Test recorded before this release names no key and was stamped when it finished, so only then is it sure to have begun after that trust. Any other proven pair is blocked again, and both rows show **Press Test on both destinations to let them prune.**
  - **What to do.** On **Backups → Destinations**, press **Test** on both rows of each blocked pair. Nothing is deleted on either until both pass; backups are still sent.
  - **Rolling back.** Safe. An older release ignores both columns, and so ignores recorded refusals. `last_tested_at` written by this release is a Test's start rather than its end, a few seconds earlier, which an older release reads as an ordinary Test time.
<a id="mcp-tools-override-new-names"></a>

- **A project that overrides `config :kiln_cms, :mcp_tools` must add the nine new tool names (#3340, #3341, #3343, #3344).** The override replaces the core list, so a tool missing from it is declared on `KilnCMS.CMS` but never served or listed. Add `update_tag`, `update_category`, `read_menus`, `read_redirects`, `read_media`, `search_media`, `read_page_versions`, `read_post_versions` and `read_entry_versions`. A project that doesn't override the list gets them with the upgrade.
  - No migration. Rolling the pin back is safe: an older release just doesn't serve the tools.
  - Overlay content types get the `:history` read on their own version tiers automatically (it is declared in `KilnCMS.CMS.VersionPolicies`); exposing it over `/mcp` still needs a `tool` in the overlay's domain and its name in `:mcp_tools`.

<a id="webdav-reserved-kind-upgrade"></a>

- **The `webdav` destination kind is now Kiln's own (part of #2222).** `webdav` joins `local`, `rclone`, `s3` and `sftp` as a kind no plugin can register. A plugin's backup destination of kind `webdav` is displaced by Kiln's adapter, and `mix kiln.plugins.doctor` reports it: "…: backup destination … takes the kind "webdav" of one of Kiln's own destinations". The destinations that plugin saved are read by Kiln's adapter from then on. Their settings don't match its fields (`url` and `username`, secret `password`), so saving, Test and every backup to them fail with a settings error.
  - **Who is affected.** Only installs with a plugin that registers a backup destination of kind `webdav`.
  - **What to do.** Write down each such destination's server, folder and account, delete it on **Backups → Destinations**, and add it again under **WebDAV server** ([Back up to a WebDAV server](../backups.md#back-up-to-a-webdav-server)). A server on your own network also needs its host in `BACKUP_WEBDAV_PRIVATE_HOSTS`.
  - **Rolling back.** Safe: there is no migration. A release without the adapter treats a WebDAV destination as one whose plugin was removed, and each backup records it failed until it is disabled or deleted ([Rolling back past WebDAV destinations](../releasing.md#rolling-back-past-webdav-destinations)).

<a id="indexnow-upgrade"></a>

- **IndexNow adds two tables (#2257).** The migration `add_index_now` creates `site_index_now` (one row per site: on/off, key, last submission) and `index_now_pending` (the per-site queue of URLs waiting to be sent). It only adds; nothing is sent until a site's admin turns IndexNow on at `/editor/indexnow`.
  - **Production only.** A deployment with `KILN_ENV_LABEL` set does not submit unless `KILN_INDEXNOW=true`; `KILN_INDEXNOW=false` turns submission off everywhere. Demo mode never submits, and the staging scrub deletes both tables' rows.
  - **New settings.** `KILN_INDEXNOW` (unset = automatic) and `KILN_INDEXNOW_SWEEP_CRON` (default `*/10 * * * *`), in [docs/environment-variables.md](../environment-variables.md).
  - **Rolling back.** Safe: an older release ignores both tables.

<a id="graphql-customfilter-complexity-upgrade"></a>

- **GraphQL queries that use `customFilter` cost more (#2446).** Each `customFilter` key now adds 5 to a query's complexity, at the top level and inside `_or`/`_and`/`_not` groups at any depth, as `customWhere` conditions already did. `customFilter` and `customWhere` on relationship lists (`relatedPosts`, a category's `posts`, a media item's `featuredPosts`, …) are priced too, once per parent row, because each parent runs its own filtered read.
  - **Who is affected.** Headless GraphQL clients whose queries already come close to the 200 cap. Example: `publishedPosts { results { title tags { name } } }` on the default 25-row page costs 175, so it takes at most 5 `customFilter` keys; a `relatedPosts(customFilter: …)` inside a default page costs 300.
  - **What to do.** Pass a smaller `limit:` on the page and/or the relationship. JSON:API and MCP are unchanged. See [Query cost](../headless-graphql-api.md).

<a id="form-schedule-retention-upgrade"></a>

- **Form schedules, limits and retention add schema, and do nothing until an admin uses them (#2264, #2265).** The migration adds six nullable columns to `forms` (`opens_at`, `closes_at`, `max_entries`, `max_entries_per_email`, `closed_message`, `retention_days`) and a new `form_retention_settings` table, one row per site. Every new value is empty, so existing forms stay open, unlimited and kept forever. The retention job (`KilnCMS.Forms.RetentionWorker`, daily at `40 3 * * *`, `KILN_FORM_RETENTION_CRON`, `false` turns it off) deletes nothing until a form or site sets a retention.
  - **Rolling back** is safe for the schema: an older release ignores the columns and the table. It also ignores what they say: a form scheduled to open later is open at once, entry limits stop applying, and retention stops deleting. Entries a retention run or an erasure already deleted are gone.
  - `form_entries_deleted` events already written show as "Unrecognized event (form_entries_deleted)" in an older release's security log, and read normally again after the upgrade.

<a id="invitation-raise-needs-platform-admin-sender"></a>

- **An invitation raises an existing member only while its sender is a standing platform admin (#2451).** Accepting an invitation as someone who already holds a lower tier on the site used to raise them to the invited tier whoever had sent it. Now `KilnCMS.Accounts.Invitations.grant_membership/4` raises only when `sent_by_platform_admin?/1` holds: the sender's account still exists, is not erased, and has the standing platform role `:admin`. Otherwise the membership is left as it is, the outcome is `already_member`, and the invitee sees "You're already a member of (site) as (tier); nothing changed." Membership tiers are a platform admin's to change, so a site admin's link (see [site-admins-invite](#site-admins-invite)) can't undo a platform admin's demotion, and an invitation whose sender is gone fails closed.
  - **Who is affected.** Invitations already pending at deploy whose sender has since been deleted, erased or demoted from platform admin. An invitee who is already a member below the invited tier keeps their tier when they accept. Joining the site and approving a waiting or rejected registration are unchanged.
  - **What to do.** If such a member should have the higher tier, change it on **Team** (`/editor/team`), or revoke the invitation and send it again as a standing platform admin.
  - **Rolling back.** Safe: there is no migration. An older release raises on any sender's invitation again, including one a site admin sent under this release.

<a id="plugin-code-blocks-refire"></a>

- **Fired `:web` artifacts of plugin blocks keep their old code-block HTML until re-fired (#2466).** The keyboard-focus pass for plugin `<pre>` blocks ([plugin-code-blocks-focusable](#plugin-code-blocks-focusable)) runs when a block is rendered, so a `:web` artifact fired before the upgrade keeps its old HTML until its document is re-published or re-fired. Run `mix kiln.refire_all` after deploying to update them all; this is the same step as the `focusable-code-blocks-upgrade` note in v1.9.0. Optional: live pages and previews pick the change up at once. No migration; rolling back is safe.

<a id="backup-before-editor-operations-upgrade"></a>

- **New Oban queue `backup_operations` and an expand-only migration (#2228).**
  - `add_backup_operation_hold_operation_ref` adds a nullable `operation_ref` column and its index to `backup_operation_holds`; older releases ignore it.
  - Nodes of the previous release don't poll the new queue, so a rolling deploy is safe. Empty trash and form deletes queued on a new node wait for one.
  - **Before rolling back**, let the queue drain. An older release never runs a job left there, and after rolling forward one more than 10 minutes old does nothing. A form whose delete was waiting stays closed until an admin opens it again. See [Rolling back past backup holds](../releasing.md#rolling-back-past-backup-holds).
  - No setting is required: both operations back up by default.
  - **Behaviour change:** Empty trash and deleting a form with submissions are now asynchronous, and a failed backup blocks them. This is a breaking change for anyone relying on immediate deletion without a working backup setup; they can set `BACKUP_BEFORE_ALLOW_FAILURE`, or `BACKUP_BEFORE_<OP>=false`.

<a id="registration-standing-admin-upgrade"></a>

- **A temporary site admin can no longer decide registrations (part of #2515).** Anyone who relied on a temporary site admin grant to clear the queue needs a standing admin membership, or a standing platform admin. See [Registrations: only a standing admin decides](#registration-standing-admin-decides).

<a id="retention-skipped-metric-upgrade"></a>

- **The retention-skipped alert is now only for a backup's own prune step (#3457).** If you alerted on `kiln_cms_backups_retention_skipped_count` to catch failed `bin/backup prune` runs, check the command's exit code instead. See [`bin/backup prune` lists what each destination would delete](#backup-prune-destination-plan).

<a id="robots-txt-upgrade"></a>

- **robots.txt rules add one table (#2469).** The migration `add_site_robots` creates `site_robots`, one row per site (`block_ai_training`, `block_ai_agents`, and `rules`, a jsonb list of groups). It only adds; a site with no row serves the same `/robots.txt` as before, every crawler allowed plus the Sitemap lines.
  - **Staging.** The staging scrub keeps the rows, like other site configuration, so a production clone serves production's rules.
  - **Rolling back.** Safe: an older release ignores the table and serves allow-all on every site, so any AI opt-out stops being published until you upgrade again.

<a id="multi-step-forms-upgrade"></a>

- **Page breaks and older releases (#2266).** No migration, no env var. Add page breaks only once every node runs this release: v1.14.0 to v1.15.x load a `page_break` row as `UnknownAtom` and show the form on one page (all answers kept); before v1.14.0 a form with an unknown type fails to load, so delete page breaks before rolling back that far. See [Forms can be split into steps with page breaks](#multi-step-forms).

<a id="erasure-account-ref-indexes-upgrade"></a>

- **Concurrent index builds (#2526, #3009).** This release's migrations build 24 indexes `CONCURRENTLY` (one per user-reference column the registration-erasure check reads, plus `newsletter_subscribers.user_id`), including on the large `notifications`, `document_events`, `media_items` and `*_versions` tables. They run outside a transaction and do not block writes, but they take longer than a plain build and read each table in full.
  - **If a build fails** (a deadlock, a cancelled deploy), Postgres leaves an INVALID index behind and re-running the migration fails with "relation already exists". Drop it with `DROP INDEX CONCURRENTLY <name>;` (names end in `_account_ref_index`; `SELECT indexrelid::regclass FROM pg_index WHERE NOT indisvalid;` lists them), then migrate again.
  - **Project overlays.** The shared versions mixin now declares a `user_id` index, so `mix ash.codegen --check` reports drift for each of your `*_versions` tables until you run `mix ash.codegen <name>` in your overlay (the example overlay ships its own migration).
  - Until the migration finishes, the old scans still apply, which is harmless. See [Faster erasing registration rejections](#erasure-account-ref-indexes).

<a id="backup-age-files-upgrade"></a>

- **Your own `.age` copies in the backup directory now count with their stamp (part of #3824, #2224).** Before this release a `.age` file in the backup directory was a stray. If you keep your own age-encrypted copies there named like Kiln's backups, the in-app retention and `scripts/backup.sh prune` now treat each as part of its stamp's backup and delete it with that backup when it ages out. The plaintext backup beside it keeps its protection: a backup counts as complete when either copy is whole, in the app, in `scripts/backup.sh prune` and on a destination. `scripts/restore.sh media` refuses a set with `.age` twins beside it, and `scripts/backup.sh verify` fails when the newest stamp holds both. Move or rename such copies before upgrading. Off-site, retention spares a `.age` copy the backup's run didn't send. No migration. See [Encrypted backup files are recognised, ahead of encryption](#backup-age-files-recognised).

<a id="form-limit-email-upgrade"></a>

- **Three migrations for the stored per-address limit, one of them a backfill that runs in the migration (part of #3843).** `form_submission_limit_email` adds a nullable `limit_email` column to `form_submissions` (instant). `form_submission_limit_email_1` builds the partial index `form_submissions_limit_email_index` on `(form_id, limit_email) WHERE status <> 'spam'` `CONCURRENTLY`, so it does not block writes but reads the whole table once. `backfill_form_submission_limit_email` then fills the column for every stored entry, in batches of 1,000 by id, each batch its own commit, writing only the entries whose email field holds a non-blank text value. An entry created outside the form pipeline on a form without a per-address limit stores no address; it is counted on its data if a limit is added later.
  - **Boot time.** Not measured; the estimate is about 1 to 3 minutes per million entries on ordinary hardware, plus the index build. The first new node's boot (`bin/migrate` before the server) waits for both. The backfill runs in the migration, not in a job, because this release counts on the column from its first request; a later backfill would reset every limited form's per-address counts until it ran.
  - **Interrupted.** Safe to rerun: the backfill writes only rows still without an address, so a rerun reads what was done and writes the rest. The backfill holds Ecto's migration lock, so nodes booting together run it once: the others wait for it, then skip it. (The `CONCURRENTLY` index migration can't hold that lock; if two nodes race on it, the second one's `bin/migrate` fails and succeeds on restart, as with other concurrent index builds.) If the index build fails or is cancelled, drop the INVALID `form_submissions_limit_email_index` with `DROP INDEX CONCURRENTLY` and migrate again ([releasing.md](../releasing.md#migrations-expand-migrate-contract)).
  - **Rolling back** is safe. The older release ignores the column, and the entries it stores (during the rolling deploy too) keep no address; this release still counts those on their data, as before.
  - The backfill reads each form's fields as they are now: an entry in a field since changed from text to email gets an address it was not counted under before. See [The per-address limit counts a stored address](#form-limit-email-stored).

<a id="filter-parameters-overlay-upgrade"></a>

- **Overlays that set Phoenix's `:filter_parameters` (part of #2508, part of #3843).** Kiln's request-log filter list moved from `config :phoenix, :filter_parameters` to `config :kiln_cms, :filter_parameters`, and core now sets Phoenix's key to `nil` and fills it at boot. A project overlay that sets `config :phoenix, :filter_parameters` itself, as the human-verification guide used to advise, keeps exactly its own list: Kiln appends neither `email` (new in this release) nor a plugin provider's response field to it. Boot warns about what it misses, with the existing `filter_parameters` and `challenge_response_fields` warnings and a new one, `filter_parameters_kiln`, naming each of Kiln's entries the overlay's list lacks.
  - **What to do.** Copy Kiln's list from `config/config.exs` into `config :kiln_cms, :filter_parameters` in the overlay, add your own entries, and remove the `config :phoenix, :filter_parameters` line. Or add the missing entries to your Phoenix list.
  - Code that reads `Application.get_env(:phoenix, :filter_parameters)` gets `nil` before boot and a compiled filter after it, not the list. Read `:kiln_cms`'s key instead.
  - No migration. See [Privacy](../human-verification.md#privacy) and [Kiln's filter list moved](#filter-parameters-plugin-fields).

<a id="plugin-location-pruning-upgrade"></a>

- **A plugin that adds `location/1` can stop pruning that ran before (#3118).** A plugin's backup destination used to be pruned whenever `BACKUP_RCLONE_REMOTE` was unset, since its location could not be told. Once its plugin implements `c:Kiln.BackupDestination.location/1` (kiln_plugin 1.8), retention compares it with its own kind's destinations, and skips it while any destination of another plugin's kind is stored (enabled or not, its plugin installed or not), or one of its own kind that can't say where it writes. The Destinations tab, the run log and `bin/backup prune --json` (`reason_code`) give `destination_overlap_possible_plugin`. On a site with two plugins' destinations, upgrading such a plugin therefore stops pruning on them until one kind's destinations are deleted.
  - Plugins without `location/1` work exactly as before. The key a destination's backups are recorded under does not change, so nothing is re-sent.
  - No migration; rolling back is safe. See [Plugin backup destinations can say where they write](#plugin-backup-destination-location).

<a id="billing-maintenance-upgrade"></a>

- **Billing's two new scheduled jobs, and what their first runs do (#3303, #3304).**
  - **The first purge deletes the backlog.** The daily retention purge (`KILN_BILLING_WEBHOOK_PURGE_CRON`, `50 3 * * *`) deletes every `processed` or `ignored` provider webhook event received more than 30 days ago, which on an instance that has run billing for a while is most of `billing_webhook_events`. To keep them longer, set `KILN_BILLING_WEBHOOK_EVENT_RETENTION_DAYS` (7 to 36500) before upgrading, or turn the purge off with `KILN_BILLING_WEBHOOK_PURGE_CRON=false`. Deleted events are not restored by rolling back.
  - **A new Oban queue, `billing_maintenance` (concurrency 1).** The purge and the hourly reconcile run on it, apart from `billing_sweeper`, which a node of the previous release still polls and which a slow provider must not hold up. A deployment that sets its own Oban `queues:` list must add `billing_maintenance`, or neither job ever runs ([deploy.md](../deploy.md), [performance.md](../performance.md)).
  - **The first reconcile runs work through the backlog.** Every `active` or `past_due` membership whose period ended more than a day ago is checked against the provider, 100 per site per hour, and any whose cancellation was lost is canceled then. It does nothing until billing is configured; `KILN_BILLING_RECONCILE_CRON=false` turns it off.
  - No migration. See [Billing webhook events are deleted after retention](#billing-webhook-event-retention) and [Stale paid memberships are reconciled](#billing-membership-reconcile).

<a id="field-sync-refused-upgrade"></a>

- **A custom field change can now be refused, and holds row locks until it commits (#3372).** Renaming, deleting or reshaping a custom field rewrites the values stored under it in the field change's own transaction (see [the fix](#field-sync-in-transaction)). Two things follow:
  - **A failed rewrite refuses the change.** Before, the field changed anyway and a failed rewrite was only logged. Now nothing changes, the fields page says "Couldn't save the field: the values stored under it couldn't be rewritten, so nothing was changed." (or the delete's equivalent), and the cause is logged at error. Code that calls `update_field_definition` or `destroy_field_definition` (the fields admin, a FieldSync import, join graduation) can get `KilnCMS.CMS.Errors.FieldValuesNotSynced` where it used to succeed.
  - **Saves wait for it.** The rewrite locks every record that stores the field until the field change commits, so on a large type, saves to those records wait for the rename to finish.
  - No migration, no setting; rolling back is safe.

<a id="federation-objects-upgrade"></a>

- **Federation: one new table, `federation_objects`, and what a rollback leaves behind (#3712).** The migration only creates the table; upgrading needs no action. It holds one row per document whose `Delete` went out after the upgrade, and the rows are never pruned (see [the fix](#federation-republish-object-id)).
  - **Documents unpublished before the upgrade aren't covered.** Nothing recorded their `Delete`, so their next publish still uses the bare object id, and Mastodon still refuses it. Publish such a document as a new document if it must reach Mastodon (a new slug alone does not help: the object id comes from the record id).
  - **Rolling back** is safe for the database: an older release ignores the table. But it has no `/ap/object/:id/:suffix` route, so the suffixed object URLs of re-published documents answer 404, and their later `Update`s and `Delete`s go out under the bare id, which Mastodon has tombstoned.

<a id="legacy-job-args-removed-upgrade"></a>

- **Upgrading from 1.10 or earlier (form mail) or from 1.11.x or earlier (automation): step through a release from 1.11.0 (form mail) or 1.12.0 (automation) up to 1.15.1 first, and let the `mail` and `default` queues drain there (#3445).** This release cancels form notification and autoresponder jobs queued by a release before 1.11, and automation jobs queued before 1.12, instead of running them.
  - **Stop-the-world deploys.** You can instead drain the `mail` and `default` queues before starting this release. Draining while old nodes still serve does not help, because they keep queuing the old shape.
  - **What was not sent.** The cancelled mail jobs are listed on `/editor/mail`, and the submissions are on each form's Entries tab.
  - **Rolling back** cannot resend them, because their data is dropped. [Rolling back past form mail jobs that carry ids](../releasing.md#rolling-back-past-form-mail-jobs-that-carry-ids) has the SQL for the drain check and for finding what was not sent. See [Legacy job shapes are no longer read](#legacy-job-args-removed).

## Breaking

<a id="form-csv-challenge-header"></a>

- **The form entries CSV header gains a last column, `challenge` (part of #2503).** It is appended after `submitted_at`, so scripts that read columns by position or by name keep working. A script that checks the exact header string must add `,challenge`. See [The entries CSV export carries the human-verification outcome](#form-csv-challenge-column).

<a id="form-field-default-value-422"></a>

- **A default value that pre-selects nothing is refused (#2718).** Code that writes a dropdown, radio, checkbox-group or rating form field (`CMS.create_form_field/2`, `update_form_field/3`: overlays, seeds; form fields have no JSON:API, GraphQL or MCP endpoint) whose `default_value` matches no option exactly, or is not a whole star count from 1 to the field's stars, now gets an `Ash.Error.Invalid` on `default_value`, and so does a change to the options, type or stars that would leave the default so. Clear or change the default first. No migration: defaults saved by older releases keep working as before (they pre-select nothing) until someone edits the default, the options, the type or the stars. See [A default that pre-selects nothing is refused](#form-default-value-must-match).


## Added

<a id="webdav-backup-destination"></a>

- **WebDAV backup destination (part of #2222).** **Backups → Destinations** offers **WebDAV server**, for Nextcloud, ownCloud, a NAS's WebDAV service, Apache's `mod_dav` or nginx with `nginx-dav-ext-module`. Kiln sends the requests itself over `Req`, with no new dependency and nothing in the image.
  - **Settings.** **Folder URL** (`https://` only), **Username** and **Password** (stored encrypted, never shown again; with two-factor sign-in, an app password). The URL and the username are where it writes, since two accounts can see different folders at one URL, and both are locked on **Edit**. A path pasted with spaces or accented letters is read as percent-encoded and stored in NFC, with the same folder-name rules as an SFTP path. Nextcloud's older `/remote.php/webdav/<folder>` is compared as the same place as `/remote.php/dav/files/<username>/<folder>`.
  - **Host policy.** As for S3 and SFTP (ADR 0069, amended): a host that resolves to a private or loopback address needs `BACKUP_WEBDAV_PRIVATE_HOSTS`, a list of its own; link-local and metadata addresses are never allowed; DNS is checked on save and pinned on every call; no redirect is followed. Unlike S3's list, listing a host never allows `http://`, since Basic auth would send the password in the clear. The certificate must verify: a self-signed one can't be used yet.
  - **Uploads.** One whole-file `PUT` with its `Content-Length` to `<name>.<tag>.partial`, a size check, then a `MOVE` into place, so no listing sees half a file. There is no resume: an interrupted upload starts over. Folders are made only below the deepest folder on the path that answers, and a path where nothing answers fails for good ("check the URL").
  - **Errors.** A fixed table that never repeats the server's words. Permanent: `401`, `403`, `405`, `412`, `413`, any `3xx`, `501`, `507`, a failed TLS handshake; to a `PUT`, `MKCOL` or `PROPFIND` also `400`, `411`, `414` and `415`; `409` to a `PUT` or a `MOVE`; `400` to a `MOVE`. A `502` to a `MOVE` is retried, and its final message points at a proxy changing the scheme or port. Any other `4xx` but `404`, and any other `5xx`, is retried within the step. A server that answers `413` before reading the upload and closes the connection looks like a dropped connection: it is retried, and the whole file is sent each time.
  - **Retention.** Listing, download and delete work for retention and rescan. A WebDAV destination can't be compared with `BACKUP_RCLONE_REMOTE`, so neither prunes while both exist. Two WebDAV folders one inside the other, on any host, port or account, block retention on both (`destination_overlap_possible_webdav`), and no Test lifts it; a destination at a server's root therefore blocks every other WebDAV destination.
  - **Telemetry.** Each request emits `[:kiln_cms, :backups, :webdav, :request]` with its duration, operation, method, status and class, never a URL, header or body.
  - See [Back up to a WebDAV server](../backups.md#back-up-to-a-webdav-server).

<a id="yearly-byday-ordinals"></a>

- **Yearly ordinal BYDAY up to ±53 (#2863).** Since #2750, `FREQ=YEARLY` with an ordinal BYDAY and no BYMONTH counts within the year, as RFC 5545 defines it, and in that scope ordinals up to ±53 are meaningful: RFC 5545 §3.8.5.3's "every 20th Monday of the year" is `FREQ=YEARLY;BYDAY=20MO`. The bound now follows the ordinal's scope: ±1..53 within a year (YEARLY without BYMONTH), ±1..5 within a month (MONTHLY, and YEARLY with BYMONTH). `0` is refused everywhere. The check runs once the whole rule is read, so the bound is right whatever order the parts come in, and a refusal names the bound that applies ("must be 1..5 or -1..-5 in a monthly rule"). An nth weekday a year doesn't have (a 53rd Monday in a 52-Monday year) is no date that year, not some other Monday.

<a id="recurrence-start-warning"></a>

- **The event editor warns when the start date isn't one of the rule's dates (#2862).** RFC 5545 calls a DTSTART that doesn't match its RRULE undefined. Kiln, python-dateutil and rrule.js don't show it; some calendar clients, Google among them, show it as an extra first occurrence. Since #2750 more rules have such a start (a yearly `BYDAY=2TU` from a March date means January's second Tuesday), so the site's listing and a subscriber's calendar could disagree about the first date without anyone noticing. The content editor now shows a note under the recurrence field: "The start date isn't one of this rule's dates. The first date shown will be …; some calendar apps also show the start date." The date comes from the same expansion the site uses (`KilnCMS.Events.Occurrences.first_unless_start/2`), in the event's time zone, and follows every edit. The note never blocks a save, and doesn't show when either value has its own error. There is no button to move the start to the first date yet.

<a id="sftp-unicode-folder-names"></a>

- **An SFTP destination's path may hold letters and digits of any script (#3426).** Folder names such as `/volume1/Sauvegardes Société`, `/Straße`, `/Резервные копии` or `/备份` can now be saved; before, a path took only ASCII letters and digits, the space and `. _ - + @ ,`.
  - **What is still refused.** Combining marks (so a word that needs one, as most Devanagari and Thai words do, can't be written yet), any space but U+0020, invisible format characters (bidi overrides, zero-width joiners), `~`, `\`, NUL and control characters, `.` and `..` as a folder name, a folder name over 255 bytes, and a path over 512 bytes. A refused path gets the existing message "the path must be folder names of letters, digits, spaces and . _ - + @ , separated by /".
  - **One spelling per name.** The path is stored in composed Unicode form (NFC) whichever way it was typed, so a name pasted from macOS in decomposed form (NFD) is the same location, and a second destination on the same host, port and login with the other spelling is refused as an overlap. A path that reaches the adapter without being saved through Kiln is refused with "the path must be written in composed (NFC) form", and one that isn't valid UTF-8 with "the path must be text".
  - **A folder the server already has in another spelling.** A folder a Mac or a NAS made in NFD is another folder to a server that compares names byte for byte. When the stored spelling is missing, Kiln looks in the parent folder: exactly one entry that reads the same in NFC is used under its own spelling, so no twin is made beside it; two or more fail every call with "two folders on the server named … differ only in Unicode composition; rename one of them". A parent the account can't list is treated as having no other spelling.
  - **Unchanged.** An S3 destination's prefix and the backup file names stay ASCII. No migration: paths saved before were ASCII, which NFC leaves as they are.
  - See [What a path may hold](../backups.md#what-an-sftp-path-may-hold).
<a id="mcp-update-taxonomy"></a>

- **`/mcp` can rename tags and categories: `update_tag` and `update_category` (#3344).** They take the record's `id` and any of `name`, `slug` and `tag_group_id` (tags) or `name`, `slug` and `description` (categories), and are listed for the same keys as `create_tag`/`create_category`: a read + write key whose owner is an editor or admin. Taxonomy has no draft, so unlike every content tool these **go live at once**: published content shows the new name, a category name in an SEO title pattern changes those titles, and a `tag.updated` or `category.updated` webhook fires with `previous_slug` when the slug moved. A slug change moves the term's feed URLs (and a tag's `calendar.ics`) **with no redirect** from the old ones; the tool descriptions tell the model to change a slug only when asked. Over `/mcp` the update runs as a bulk update with no row loaded, so the webhook and the delivery-payload bust now decline the atomic form there and read the stored row, which is how `previous_slug` stays right. See [MCP](../mcp.md#tags-and-categories).

<a id="mcp-read-menus-redirects"></a>

- **`/mcp` can read the site's menus and redirects: `read_menus` and `read_redirects` (#3343).** `read_menus` returns each menu's **delivered** tree (key, name, locale, nested items with `label`, `url`, `link_type`, `children`, and `target_type`/`target_id` for a content link), never the stored rows, for every key: hidden items, links to unpublished content and links outside the key owner's audiences are left out with their children, as on the site. It is a new generic action, `Menu.delivered` (code interface `CMS.list_delivered_menus`, over `KilnCMS.CMS.Menus.delivered/3`), because a row filter on menu items can't prune subtrees or check each target's publish state. Two things differ from the site header: the tree is resolved with the key owner's audiences, where the header always uses the public one, and there is no locale fallback (a locale with no variant returns `[]`). A call resolves at most 50 menus and is refused past that rather than truncated; pass `key` or `locale`. `read_redirects` lists the world-readable 301 redirects (`path` is the type prefix plus the old slug, no locale prefix), 25 a page, so filter on `path`. See [MCP](../mcp.md#menus-and-redirects).

<a id="mcp-read-media"></a>

- **`/mcp` can find media to attach: `read_media` and `search_media` (#3340).** They list or search the library under the key owner's media policy and return the fields a model picks an asset by (`id`, `filename`, `content_type`, `url`, `alt`, `caption`, `decorative`, dimensions, duration, focal point, `audience`, `byte_size` and `kind`), not the size variants, download count, storage columns or upload time. **Quarantined uploads are never listed over `/mcp`, for any role** (`Preparations.ExcludeQuarantinedOnMcp`), though the editor's library and the other APIs still show them to editors: their `url` doesn't serve a file yet. There is still no upload tool. See [MCP](../mcp.md#the-media-library).

<a id="mcp-version-history"></a>

- **`/mcp` can read a document's version history: `read_page_versions`, `read_post_versions` and `read_entry_versions` (#3341).** They take `document_id` and list its versions newest first, 20 a page (up to 100, next page by `after`), each with `id`, the action that wrote it, `version_inserted_at`, `user_id`, `change_severity` and `change_note`. No other API returns `version_inserted_at` or `user_id`. `include_changes: true` adds each version's `changes`: the delta of that write (the whole `block_tree` on a body edit), not a snapshot. They can't filter or sort on `changes`, since the masking of private fields runs after the query. The tools read a new `:history` action in `KilnCMS.CMS.VersionPolicies` (`CMS.list_page_history/2` and siblings) under the existing version read policy:
  - editors whose read scope covers the type, and admins, read any document's history, with a read or a write key;
  - a `draft_write` key reads its own drafts' history only, with private custom fields and unreadable reference snapshots removed from `changes` and other people's `user_id` blanked (`MaskVersionFields` now masks every reader below editor);
  - a viewer's key, and an editor outside its read scope, is offered the tools but always gets `[]`: ash_ai lists a read tool whenever its policy might return rows.

  See [MCP](../mcp.md#version-history).

<a id="backup-settings-tab"></a>

- **The Backups pages have a read-only Settings tab (part of #2231).** Platform admins open it from the tab bar, between Destinations and Log (`/editor/backups/settings`, `KilnCMSWeb.BackupSettingsLive`). It lists the backup settings this server runs with, one row each, with the variable's name and where the value came from: **Environment** (set there and used), **Not set in the environment** (unset or blank, so the default, or a value another config file set) or **Your value was refused, default used** (set to something the boot refused with a warning). Until now the only way to see what a deployment ran with was to read its environment and the boot log. The rows are `BACKUP_ENABLED`, `BACKUP_DIR`, `BACKUP_KEEP_DAYS`, `BACKUP_STALE_AFTER_HOURS`, `BACKUP_MEDIA_PART_MB`, `BACKUP_MEDIA_EXCLUDE`, `BACKUP_LOCK_WAIT_SECONDS`, `BACKUP_FREE_SPACE_CHECK`, `BACKUP_RCLONE_REMOTE`, `BACKUP_RCLONE_REMOTE_PRUNE` and the four `BACKUP_BEFORE_*` variables. Below them is the admin's own backup-email choice, with a link to change it.
  - **What it never shows.** `BACKUP_RCLONE_REMOTE`'s value (a remote can carry credentials; the row says only **Set** or **Not set**), `BACKUP_DATABASE_URL` (no row) and a refused value's raw text.
  - **While the console shares an origin** (`KILN_CONSOLE_HOST` unset and more than one organization), the page shows the shared-origin notice and hides `BACKUP_DIR` and the `BACKUP_MEDIA_EXCLUDE` patterns, which are paths on the server. The History tab still shows the backup directory, so this keeps the new page from adding to what a shared origin exposes, nothing more.
  - **Read-only.** The settings are environment variables: change one on the server and restart. The page has no form.
  - **Where the source comes from.** `config/runtime/prod/backups.exs` now reads each `BACKUP_*` variable once and records a `sources:` map (variable name to `:env`, `:default` or `:refused`) under `KilnCMS.Backups` and `KilnCMS.Backups.Before`, read by `KilnCMS.Backups.Settings.rows/0`. The values and the boot warnings are unchanged. The map is only written in production, so in development and test every row reads **Not set in the environment**.
  - No migration; rolling the pin back is safe.

  See [The Settings tab](../backups.md#the-settings-tab).

<a id="backup-setup-page"></a>

- **Backups have a setup page (part of #2231).** A deployment with in-app backups on, no enabled schedule and no good backup from the last 8 days shows a **Backups aren't set up yet** banner on the Backups tab, and the overview's "Backups aren't set up yet" strip gains a **Set up backups** link. Both open `/editor/backups/setup` (`KilnCMSWeb.BackupSetupLive`, platform admins only), four steps that each count as done from what the server already knows:
  - **Schedule**: done when every part of the server (database, and media when there is a `MEDIA_DIR`) is on an enabled schedule that can run here, or host cron backed it up in the last 8 days. Two presets add schedules as the admin, in the default time zone: **Daily** (everything at 03:00, kept 14 days) and, with media, **Database daily, files weekly** (database daily at 03:00 for 14 days, media weekly at 04:00 for 28 days). With `KILN_BACKUP_SCHEDULER_CRON=false` the step stays open and says why.
  - **Off-site copy**: done with `BACKUP_RCLONE_REMOTE` set or an enabled stored destination. Each kind's button opens the Destinations tab's own form (`?new=<kind>&return=setup`), which returns to setup once the destination is saved enabled; an SFTP destination stays there until its host key is trusted and it is enabled. **Not now** keeps backups local and skips the Test step.
  - **Test**: done when an enabled destination's last Test passed; `BACKUP_RCLONE_REMOTE` counts without one.
  - **First backup**: **Back up now**, the Backups tab's own request; done when every part has a verified good backup.
  - **Nothing is stored.** The steps are worked out on each read, so a reload or another admin sees the same; only `?step=` and `?offsite=later` live in the address. The page says backups are set up only when the Backups tab shows no alarm.
  - **While the console shares an origin**, the presets, adding and testing destinations, and Back up now are off, as on the other Backups pages.
  - `KilnCMS.Backups.Setup` holds the step rules, and `KilnCMS.Backups.cron_backup_seen/1` answers whether host cron backed a component up lately with a failed read as `{:error, _}`. No migration; rolling the pin back is safe.

  See [Set up backups](../backups.md#set-up-backups).

<a id="builtin-name-warning"></a>

- **The field editor warns when a new field's machine name is also a built-in column (#2358).** A built-in name always wins on the API (#2292): `filter[title]` means the built-in column. When a new field's machine name is also a built-in column of a selected type (`title`, `tags`, `type_name`), the Add form at `/editor/fields` shows a warning that names the types and gives the `custom_filter[name]` / `custom_sort=name` spelling. It is a warning only; the field still saves.

  See [Name a field like a built-in column](../extending-content.md#name-a-field-like-a-built-in-column).

<a id="indexnow"></a>

- **IndexNow notifications on publish (#2257).** An admin can turn on IndexNow at **Configure → Outbound → IndexNow** (`/editor/indexnow`). Kiln then generates the site's key, serves it at `/indexnow.txt`, and submits a page's URL to `api.indexnow.org` (shared with Bing, Yandex, Seznam, Naver, Yep and others) when a public page is published, edited while live, unpublished, archived or trashed — scheduled publishes and content releases included.
  - **Never submitted:** drafts, `noindex`, members-only and passphrase-locked pages, and pages whose canonical URL is another page.
  - **Batched.** URLs are queued per site and sent in one request about a minute after the first change (at most 10,000), so a release of 500 pages is one request. A failure backs the site off (the engine's `Retry-After`, else 5 minutes doubling, at most a day); a sweep (`KILN_INDEXNOW_SWEEP_CRON`) retries what is left.
  - **Visible.** The page shows the last submission, its outcome, what is waiting and the engine's answer. See [IndexNow](../seo.md#indexnow).

<a id="seo-bulk-editor"></a>

- **SEO bulk editor (#2259).** The SEO panel worked one document at a time. **Editor → SEO bulk editor** (`/editor/seo`) shows one content type's documents, 50 a page, with the SEO title, meta description, keywords and social image editable in place, each cell with its character count and the analysis panel's findings as you type. Filter by locale, status, or problem: missing, too short or too long SEO title or description, no focus keyphrase, or no social image. The bounds are the panel's own.
  - **Saved like Save draft.** A draft is updated directly; a published document gets the edit in its working copy, and readers see nothing until someone clicks **Publish changes** in the editor. So permissions, field grants, version history and conflict detection apply to every row. A row someone changed since the page loaded is not saved: it reloads with their version and keeps your edits on top. Shared fields on a translation are read-only.
  - **AI.** When AI drafting is configured, **Suggest with AI** proposes a title, description and keywords per row; **Use suggestion** fills the cells, and nothing is saved until **Save changes**. See [Bulk editing](../seo.md).

<a id="form-entry-key-rename"></a>

- **Rename a form field's key in the entries already received (#2344).** Renaming a field's machine name used to leave every earlier entry under the old key. After such a rename the field panel now offers **Rename the key in these N entries too**, with a confirmation. It moves the values in one transaction, under locks on the form and its fields, and refuses if the field has been renamed again or the old name is taken again. An entry that already holds a value under the new key is left as it is and counted as skipped: a value is never overwritten. The change is recorded in the site's security log. Webhooks already sent and exports already downloaded keep the old key. See [Rename the key in existing entries](../forms.md).

<a id="webhook-rotation-security-log"></a>

- **Webhook signing-secret rotations are in the security log (#2383).** Each rotation on `/editor/webhooks` writes a `webhook_secret_rotated` entry to the site's security log, with the admin, their address and browser, the endpoint and its format — never the secret or the URL. The entry is written with the rotation, so a rotation that can't be logged doesn't happen. Filter by **Webhook signing secret rotated** on `/editor/security-log`. No migration; on a rollback older releases show these entries as "Unrecognized event". The decision not to keep a dual-secret window, and to leave the endpoint's health counters alone, is recorded in [ADR 0106](../decisions/0106-a-webhook-secret-rotation-replaces-the-secret-at-once-and-leaves-the-endpoints-health-counters-alone.md) (#2382).

<a id="field-grant-sync"></a>

- **Field grants travel between environments (#2439).** Per-field read and write grants live on custom roles, not on field definitions, so a field sync carried the fields but not who may use them. `mix kiln.fields.export --grants` writes each custom role's `field_grants` and `field_read_grants` to a separate `kiln-role-field-grants` document, and `mix kiln.fields.import` applies it with the same diff and dry run (`KilnCMS.Release` takes `grants: true`).
  - Roles are matched by name; a role the target lacks is refused, and roles are never created or deleted. Membership overrides are not carried.
  - Platform admin only, both ways. Removing a type from a role widens access, so it is blocked without `--allow-widening`.
  - Run order in a target: definitions first, then grants. See [Role field grants](../field-sync.md).

<a id="field-sync-prune-types"></a>

- **`--prune-types` archives admin-defined types (#2440).** `mix kiln.fields.import --prune-types` archives every admin-defined type the file does not list; compiled types are never touched. A type with entries needs `--allow-data-loss`. Archiving is a soft delete: entries are kept and the type can be restored. A file listing a type that is in the trash is refused with "restore it first". `--prune` is unchanged and still acts only inside the types the file lists. The YAML format the issue also asked for is not added: the only YAML parser in the dependency tree is a dev/test-only one, so a release could not read the file; [docs/field-sync.md](../field-sync.md) suggests `yq`.

<a id="form-schedule-entry-limits"></a>

- **Forms can open and close on a schedule, cap their entries, and say why they are closed (#2264).** The builder's **General** tab has a new **Availability** group:
  - **Schedule.** **Opens** and **Closes**, typed in the form's time zone and stored in UTC. The form is open from **Opens** and closed from **Closes**, both inclusive. A badge shows **Open now**, **Not open yet**, **Closed** or **Inactive**. A submission outside the window is refused before its fields are checked, honeypot included. A page decides open or closed when it renders, so a cached page can take a few minutes to catch up, but submissions are refused on time.
  - **Maximum entries.** Counts stored entries that are not spam, so deleting entries (or marking them spam) makes room again. It is checked when the entry is stored, under a per-form advisory lock, so concurrent submissions never exceed it. A full form refuses every submission, spam included. A page can't tell that a form is full: the fields keep showing until a submission is refused, and the **Entries** tab shows "48 of 50 entries stored."
  - **Maximum entries per email address.** Counted by the first email field the visitor fills in, trimmed and case-insensitive. A visitor over the limit gets a field error, "This email address has already been used to send this form." That refusal confirms an address has already sent the form, and anyone can use someone else's address first. It never refuses spam, and does nothing on a form without an email field. There is no per-session limit.
  - **Message while closed.** Shown in place of the fields on form blocks, the form's own page and the embed, and on the page after a refused submission (headed **This form is closed**, HTTP 200). Without a message, Kiln's own text is used. **An inactive form with a message shows it** instead of answering 404 or rendering nothing; one without a message is unchanged.
  - **API.** `GET /api/forms/:slug` adds `accepting`, `closed_message`, `opens_at` and `closes_at`. A full form reads `accepting: true` until a submission is refused. A closed form's `POST /api/forms/:slug` answers 422 with `closed: true`, `reason` (`not_open_yet`, `ended`, `full`, `inactive`), `message`, and the `errors.form` text an inactive form always had. All keys are additive.
  - See [Open and close a form on a schedule](../forms.md#open-and-close-a-form-on-a-schedule), [Limit how many entries a form takes](../forms.md#limit-how-many-entries-a-form-takes) and [Say why a form is closed](../forms.md#say-why-a-form-is-closed).

<a id="form-entry-retention"></a>

- **Form entries can be deleted automatically, and erased by email address (#2265).** Until now only spam was deleted on a schedule; other entries were kept until an admin deleted them.
  - **Site default.** **Forms → Form settings → Keep form entries**: Forever (the default), 30, 90, 180, 365 or 730 days.
  - **Per form.** On the **General** tab, **Keep entries**: Site default, Keep forever (whatever the site says), or a number of days. The **Entries** tab says how long entries are kept, and each entry shows "Deleted on <date>".
  - **The job.** `KilnCMS.Forms.RetentionWorker` runs daily at 03:40 UTC (`KILN_FORM_RETENTION_CRON`, `false` turns it off). It runs as its own system actor, `:form_retention`, which may only read forms and the site default and run `FormSubmission` `:prune_expired`. That action works the cutoff out itself. It deletes every status, spam included. **The first run after you set a retention deletes the whole backlog** older than it. There is no automatic CSV export before deletion: export from the **Entries** tab first.
  - **Erasure by email.** **Forms → Form settings → Erase a visitor's entries** deletes every entry on this site where an answer is exactly the address (trimmed, case-insensitive). It does not match an address inside a longer answer. It does not reach mail already sent, `form.submitted` webhook deliveries already made (the receiver keeps them, and so does the delivery log until it is pruned), CSVs already exported, or backups. Admin-only, this site only. Erasing a user account doesn't touch form entries.
  - **Audit.** Each run that deletes entries from a form, and each erasure request (even one that matched nothing), records a new `form_entries_deleted` security event: the count, `reason` (`retention` or `erasure`), and the form for retention. Never the address or entry data.
  - See [Delete old entries automatically](../forms.md#delete-old-entries-automatically), [Erase entries by email address](../forms.md#erase-entries-by-email-address) and [Data flows](../data-flows.md).

<a id="content-export-audit-trail"></a>

- **Content-list exports are in the security log (#2377).** Every CSV or JSON download from **Export** on `/editor` (including **Export selected**) writes a `content_exported` entry to the site's security log when the download ends — finished, abandoned by the browser, or stopped at the row or time limit or by an error. It records the person, their address and browser, the type scope, format, rows actually sent, the field columns, whether a private field was among them, the size of a selection, and the outcome; never a cell value, the filter text or the ids. Admins see it on `/editor/security-log` under **Content exported**, with a line under each entry such as "CSV · product · 214 rows · private fields included · columns: price,cost"; the security-log CSV carries no metadata, so those details are on the page only. A refusal before the download starts (403, 400, 413, 429) and a `HEAD` request are not recorded. Frequent exporting adds rows that count toward the security-log CSV's row cap. The `[:kiln_cms, :content_export, :stop]` telemetry event now carries `outcome`, and an aborted download now emits `[:kiln_cms, :content_export, :exception]` with `kind`, `reason` and `stacktrace` (before, it emitted nothing). See [Find who exported private fields](../security-events.md#find-who-exported-private-fields). No migration; on a rollback older releases show these entries as "Unrecognized event".

<a id="site-admins-invite"></a>

- **Site admins invite people to their own site (#2451).** **Registrations** (`/editor/registrations`) has an **Invite someone** form (an **Email** and a **Site tier**, *Viewer* or *Editor*) and lists the site's **Pending invitations** with **Resend** and revoke. Team stays a platform admin's page. Steps: [Invite someone as a site admin](../account-administration.md#invite-someone-as-a-site-admin).
  - **Who.** A standing admin of the site, on that site's own host. The new `KilnCMS.Accounts.Checks.SiteAdminOfInvitationOrg` sits below the platform-admin bypass on `Invitation` `:for_org`, `:invite`, `:resend`, `:revoke` and `:add_or_invite`. The invitation's org must be the request's tenant, so a script on another site's pages can't act through a visiting admin's session. A temporary site admin is refused, and so is a temporary platform admin who stands admin of the site (`StandingAdminOnly`).
  - **The cap.** Only `:editor` or `:viewer` with no custom role. For resend and revoke the cap is checked on the row and on the new values, and again on the stored row under a lock (`Changes.LockInvitationWithinCap`). Admin-tier and custom-role invitations stay a platform admin's.
  - **It only invites.** For a site admin, `add_or_invite_member/2` never reads an account or membership. It returns `:invited`, `:reinvited` or the `:already_invited` refusal whatever the address holds, so it can't be used to learn who has an account. An invitation it sends never raises an existing member ([invitation-raise-needs-platform-admin-sender](#invitation-raise-needs-platform-admin-sender)). A suppressed address, or one whose per-address invitation budget is spent, is refused as `:undeliverable` ("Couldn't send an invitation to that address."), not `:suppressed` or `:mail_budget`, because the instance-wide list and the budget both record what other sites have mailed.
  - **Resend makes you the sender.** A site admin who resends a platform admin's invitation becomes its `invited_by`. From then on it no longer raises an existing member, and the instance's single sign-on no longer admits on it.
  - **From code.** `KilnCMS.Accounts.add_or_invite_member/2` with `actor:` a site admin and `tenant:` the site (struct or id); without the tenant, it is `Forbidden`.

<a id="sso-accepts-invitations"></a>

- **Single sign-on accepts a pending invitation (#2450).** An address with **no account** and a live invitation can accept it by signing in with SSO. The provider's verified address stands in for the mailed link. The account, the membership at the invited tier, the consumed invitation and an `invitation_accepted` event (`via` `sso`) commit together, with the invitation re-read `FOR UPDATE` and its sender checked again.
  - **A site's own provider** (`SiteSso.Admission`) honours that site's invitation from any sender, with open registration on or off. **New accounts from this site's single sign-on wait for approval too** does not hold an invited address. An admin-tier invitation still needs its sender to be a standing platform admin. The new account holds only that site's membership.
  - **The instance's provider** (`register_with_sso`) honours invitations only under invite-only, and only those a standing platform admin sent, all of them at once. A site admin's invitation needs its link or that site's provider, because this provider signs in to the whole deployment, not to that site. Under open registration nothing changes: SSO creates a `:viewer` and the invitation stays for the link.
  - **Unchanged.** An existing account, an unconfirmed one included, signs in as before and accepts with the link. An expired, revoked or other site's invitation admits nobody, and the refusal is identical to an uninvited address's. See [Single sign-on](../sso.md).

<a id="invitation-accepted-event"></a>

- **Every accepted invitation is in the security log (#2575).** A new event type, `invitation_accepted` (*Invitation accepted*), is recorded on each accept in the invited site's log. The person is the invitee and the target the invitation. Metadata:
  - `outcome`: `joined`, `raised` or `already_member`.
  - `role`: the tier now held.
  - `via`: `link` or `sso`.

  It sits beside the `role_granted` or `registration_approved` of the membership. It is recorded on its own when nothing changed, so an invitation that drops off **Pending invitations** without changing anything is still on the record. It is written in the accept's transaction (`KilnCMS.Accounts.Invitations.honour/4`): a rolled-back accept records nothing, and a failed write rolls the accept back.
  - **Direct add.** **Add or invite** for an address with a pending invitation used to drop the invitation silently. It now retires it through `Invitation` `:retire`, recorded as `invitation_revoked` with the adding admin as the person. Team says so under **Pending invitations**: "Changing a member's tier or custom role, or removing them, deletes their pending invitation. So does adding an invited address directly."
  - **Rolling back.** Safe: `type` is a `KnownAtom` column (#2509), so an older release reads these rows as an unrecognized event.

<a id="headless-recovery-and-admin-lift-pause"></a>

- **A headless front end can start an account recovery, and a platform admin can lift a sign-in pause from the console (#2511).** Until now `/api/auth` had only sign-in and its second step, and nothing in `/editor/accounts` cleared an account's sign-in pause.
  - **`POST /api/auth/recovery`** takes `{"email": "...", "kind": "password_reset" | "magic_link" | "sign_in_unlock"}`. It answers `202 {"status": "accepted"}` for every address (unknown, known, paused, held, erased, out of mail budget), before anything is looked up. Each kind runs the same action as the browser form, so restore holds, per-address mail budgets and the unlock link's site binding all apply. It is charged once to the per-IP `auth` limit and follows the admin allowlist's sign-in setting. It returns `422` `missing_parameters` or `invalid_kind` only for bad input. Redeeming stays in the browser. An unlock request's security event records `surface: "api"`. See [Start an account recovery from your app](../api.md#start-an-account-recovery-from-your-app).
  - **Lift sign-in pause** on an account's page in `/editor/accounts` does what the emailed unlock link does, and nothing more. Only a standing platform admin can use it, and only for an account that is a member of the console's site. It asks for confirmation and is recorded as `sign_in_pause_lifted` in that site's security log. A paused account shows a **Sign-in paused** badge there. See [Lift a sign-in pause for someone](../account-administration.md#lift-a-sign-in-pause-for-someone).
  - **Shed counters.** `kiln_cms_accounts_sign_in_unlock_shed_count` and `kiln_cms_accounts_recovery_request_shed_count{kind}` are now exported ([observability.md](../observability.md)).
  - **Hints.** `/sign-in/unlock` says to ask on the site you sign in to. The refusal page says a link opened on another site still works from the email. The security log shows each refused unlock's reason, with a tooltip.
  - Amends [ADR 0023](../decisions/0023-an-unlock-link-lifts-only-the-account-pause-and-the-pause-stays-undisclosed.md). No migration, no new setting; rolling back is safe.

<a id="security-posture-follow-ups"></a>

- **Security posture follow-ups (#2523).** Guide: [Security posture](../security-posture.md). Why: [ADR 0107](../decisions/0107-a-posture-check-reads-the-enforcing-resolver-and-a-plugin-check-runs-with-no-actor-under-a-deadline.md).
  - **A plugin can no longer hang the page.** Its `security_checks/0`, `name/0` and its checks' `title/0`, `description/0`, `scope/0`, `id/0` and `timeout/0` are read in a process of their own, one per plugin, with one second for the lot. Before, a blocking `title/0` held the page and one of the site's three report slots.
  - **…and can't turn it green.** When a plugin's checks can't be read (too slow, a crash, or no room on the server), its checks are replaced by one **Plugin security checks** line (`core.plugin_checks_unread`, under **This site**) that is **Could not run** and names the plugins in **Details**. The server log says why. The JSON endpoint shows that line too: a new core id, which the open contract allows.
  - **Translated titles.** A plugin's own `gettext` now gets the reader's locale (`Gettext.get_locale/0`).
  - **A broken `security_checks/0` is logged** once per plugin per server ("`<plugin>`.security_checks/0 raised…"), not silently skipped.
  - **"Set in the environment"** replaces the missing **Fix** link on Kiln's installation rows that are changed through environment variables (exposed endpoints, human verification, backups before risky operations, and HTTPS on production builds).
  - **System → Plugins** counts each plugin's **Security checks**.
  - A finished check's kill timer is now cancelled.
  - No migration, no new environment variable. The last use of an API key is still not recorded (it needs a schema change), so the API-key check still goes by key age.

<a id="security-posture-json-pointer"></a>

- **The Security posture page points to `GET /api/security/posture` (#2645).** A line under the summary names the endpoint and links to [Security posture (monitoring)](../api.md#security-posture-monitoring). The endpoint answers JSON only: an `Accept` that names neither JSON nor a wildcard is `406`, after the admin allowlist and before the rate limit (`*/*`, `application/*` and no `Accept` header are all fine). The endpoint's settled design (30-second per-node cache keyed by site and scope set, details stripped before caching; `draft_write` keys refused whoever owns them; allowlist before authentication; an open, additive contract) is recorded in [ADR 0108](../decisions/0108-the-posture-json-is-a-cached-open-contract-behind-the-allowlist-and-never-answers-a-draft-write-key.md).

<a id="overlay-trashed-writes-opt-out"></a>

- **An overlay can opt one of its own update actions out of the trash guard (#2530).** Every update action on a content resource refuses a trashed row (`KilnCMS.CMS.Changes.RefuseTrashed`, #2332). Until now an overlay had no way out for an action that writes trashed rows on purpose, such as a maintenance sweep that must reach the trash or a restored record comes back stale.
  - Such an action now carries `change {KilnCMS.CMS.Changes.AllowTrashedWrites, reason: "…"}` in its own `change` list.
  - The marker is read off the action definition, never off anything the caller passes. Your other update actions, and the generated ones, are still refused.
  - A marker with no reason, one in the resource's `changes` block, one on a non-update action, or one with a `where:` is a compile-time warning. A `--warnings-as-errors` build fails on it.
  - `RefuseTrashed.exempt?/1` and `RefuseTrashed.exempt_actions/1` report what is exempt.
  - `Example.Catalog.Product.:retag` is the worked example. Guide: [Overlay contract](../overlay-contract.md).

<a id="backup-before-editor-operations"></a>

- **Empty trash and deleting a form with submissions back up first (#2228).** Both now take a backup of the database before they delete anything. The backup is kept out of retention until the operation succeeds. If the backup fails, nothing is deleted.
  - **What the editor sees.** After **Empty trash** is confirmed, the Trash page says it is waiting for a backup. Once the backup is ready it says the trash is being emptied, then reloads with the counts. A form with submissions is closed to new submissions at once and reads **Deleting after a backup…** until it is deleted. If the backup doesn't happen, the page gives one sentence saying why, the trash is left as it is, and the form is opened again. A form with no submissions, or an empty trash, needs no backup and works as before.
  - **How it runs.**
    - One Oban job per operation, in a new `backup_operations` queue (3 at a time). The job takes or reuses the backup, holds it, asks again that the person is still an admin of the site, and deletes as that person through the same permissions as before.
    - It is never retried, and does nothing if it starts more than 10 minutes late. So restoring a backup never repeats a deletion.
    - Limits: at most 3 backups per operation, at most 3 operations waiting at once, and a 2-hour wait for the backup.
    - A reused backup that predates the request covers only what it has. Items trashed later stay in the trash, and newer submissions mean another backup is taken.
  - **Holds that end on their own.** A hold the job won't use (the person isn't an admin any more, the backup doesn't cover the deletion, or its `.keep` couldn't be made) ends as `abandoned` with `refused:<reason>`. It needs no platform admin. The Backups page shows "operation refused before it started (REASON)".
  - **Clearer Release wording.**
    - "held (outcome unknown)" now says to check whether the operation ran before releasing.
    - A hold nothing reported an end for in 24 hours now reads "held (no end reported)" and never says the operation "didn't finish".
    - A failed operation's hold says the deletion may have got part-way.
  - **Settings, environment only:**
    - `BACKUP_BEFORE_EMPTY_TRASH` and `BACKUP_BEFORE_DELETE_FORM` (default `true`; `false` deletes at once, with a warning).
    - `BACKUP_BEFORE_EMPTY_TRASH_REUSE_MINUTES` and `BACKUP_BEFORE_DELETE_FORM_REUSE_MINUTES` (0–1440, default 10).
    - `BACKUP_BEFORE_ALLOW_FAILURE` with `empty_trash`, `delete_form` or `all` lets a failed backup through.
  - **Where it shows.** Backups → Settings lists `BACKUP_BEFORE_EMPTY_TRASH`, `BACKUP_BEFORE_DELETE_FORM` and their `_REUSE_MINUTES` settings, noting "Off while in-app backups are off" when that applies. The **Backups before risky operations** posture check now judges all three operations: it warns about a `BACKUP_BEFORE_ALLOW_FAILURE` override for any operation that still takes a backup, and names the operations that take none. While a form waits to be deleted, the forms list hides its public addresses and embed code.
  - **Not covered:**
    - The per-item **Purge** and the nightly trash purge still delete without a backup.
    - Neither operation has an API path, so JSON:API, GraphQL and MCP are unchanged.
    - A plugin install is a rebuild and deploy, so the boot's pre-migrate backup covers it.
  - See [Backups before an editor operation](../backups.md#backups-before-an-editor-operation) and [ADR 0111](../decisions/0111-an-editor-operation-runs-in-a-one-attempt-job-that-holds-its-backup-and-a-hold-it-wont-claim-ends-refused.md).

<a id="backup-overview-status-facts"></a>

- **Where backups stand, on the home page (#2231).** Platform admins' backup strips on the Overview now list three short facts under their headline: when the next backup is, how long ago the last verified backup was, and how the last backup was copied off-site. Each fact that needs fixing is marked, and a broken off-site copy links to the Destinations tab. While nothing is wrong there is still no banner: one quiet line under the grid says the same thing. See *Where backups stand, on the Overview page* in [backups.md](../backups.md).
  - The Overview's backup strips said what was wrong but not where things stood. Now both strips (the neutral "Backups aren't set up yet" one and the red one) carry three facts, taken from the same status the Backups tab reads:
    1. the schedule ("Next backup in 3 hours", or which part isn't scheduled here, or "No in-app schedule (host cron, if set up)");
    2. the last verified backup, measured from the part backed up longest ago, so it never looks fresher than the weaker part;
    3. the off-site copy, as a count ("Copied off-site to 1 of 2 destinations").
  - A fact that needs fixing gets a warning icon. When the off-site copy needs fixing, a **Check off-site destinations** link opens the Destinations tab. When nothing is wrong, one muted line sits under the grid ("Backups · Next backup in 5 hours · Last verified backup 3 hours ago · Copied off-site to 2 destinations · Open Backups →"). It has no box or colour, so the red strip still stands out.
  - Platform admins only. The facts give counts and times, never destination names, rclone remotes or server paths, so they are the same whether or not the console shares an origin.

<a id="admin-second-factor-reset"></a>

- **Reset someone's two-step sign-in (#2536).** Once a site requires two-step sign-in, a person who loses their authenticator app and every recovery code, and has no passkey, had no way back. A standing platform admin can now open the person's page in **Accounts** (`/editor/accounts/:id`) and click **Reset two-step sign-in**. In one step this:
  - turns their authenticator app off and deletes its recovery codes;
  - deletes every passkey;
  - signs them out of every browser, app and held sign-in.

  On their next sign-in they use their password or an emailed link, and a site that requires two-step sign-in asks them to set up a new factor first.
  - **Who:** standing platform admins only. A temporary platform admin, a site admin, an editor and a viewer are refused, and so is your own account (use Settings). The account must be a member of the site whose console you're on, not erased, and hold a factor. A platform admin's account, standing or temporary, has no button: the console refuses it (#3844).
  - **Proof:** you confirm with your own second factor: a sign-in verified in the last 15 minutes, or a code from your authenticator app, counted against your own attempts.
  - **Recorded:** a new security event, **Two-step sign-in reset by an admin** (`second_factor_reset`). It names you and the account and counts the factors removed. It goes to the site's log, raising its "A second factor was removed" alert, and to the instance log.
  - **Email:** the person gets one email naming you by display name, saying what their next sign-in asks for and, if they didn't ask for it, linking to a password reset.
  - **A platform admin's account (#3844):** the console won't reset it, so one admin session (stolen or left open) can't open another admin account. Whoever runs the server resets it with `bin/kiln_cms rpc 'KilnCMS.Release.reset_second_factor("ops@example.com")'` (email or id). It does the same reset, records `second_factor_reset` with `via: release` and no actor in the log of every site the account belongs to and in the instance log, emails the owner (saying it was done on the server), and tells **every platform admin** by email and in the bell (a new platform notice, `second_factor_reset_from_server`); if that notice can't be written, nothing is reset. It is also the way back for an install whose only platform admin lost every factor. See [Reset a platform admins two-step sign-in on the server](../account-administration.md#reset-a-platform-admins-two-step-sign-in-on-the-server).
  - **Off** while the console shares an origin with several sites (set `KILN_CONSOLE_HOST`). API keys and push devices are not touched. No migration.
  - See [Reset two-step sign-in for someone else](../account-administration.md#reset-two-step-sign-in-for-someone-else).

<a id="plugin-health-guide-and-api"></a>

- **A badge guide and a monitoring pointer on System → Plugins; more detail in the plugin health API (#2567, #3140, #3138).** The Plugins section now ends with **What these badges mean** (the badge guide), and a line pointing monitors to `GET /api/security/plugin-health`. That endpoint now adds which versions fix a security notice (`patched`) and, when a package changed on Hex since the build, both checksums (`integrity.locked`, `integrity.registry`). Every key is always present and `null` when it doesn't apply, so existing consumers are unaffected.

<a id="backup-encryption-settings"></a>

- **Backup encryption settings, not applied yet (#2224).** Kiln can now read, check and show the keys future backups will be encrypted to. This release encrypts nothing.
  - **The format.** Encrypted backups will be standard age files (age-encryption.org/v1) to the post-quantum hybrid recipient type `mlkem768x25519`. `age` 1.3 or later can decrypt them with no Kiln code involved. The implementation passes the 85 non-passphrase vectors of the community age test kit (CCTV), 18 of them post-quantum. See ADR 0112.
  - **Two ways to set it.** `BACKUP_ENCRYPTION_KEY` (or `_FILE`) takes an identity from `age-keygen -pq` (`AGE-SECRET-KEY-PQ-1…`): the node can then encrypt, verify and restore. `BACKUP_ENCRYPTION_RECIPIENT` (or `_FILE`) takes one or more `age1pq1…` recipients: the node can only encrypt, and the key stays offline. Both may be set together.
  - **Fails closed.** A malformed value, a variable set together with its `_FILE` twin, or a runtime whose OpenSSL lacks ML-KEM (before 3.5) stops the boot with a message that names the variable but never its value. Backups are never written in plaintext in its place.
  - **What Settings shows.** **Backups → Settings** lists both as Set or Not set, with a 16-character key id (a public fingerprint) and "Not applied to backups yet". The key is never shown.
  - **Losing the key loses the backups**, once a later release applies it. Keep it outside the server.
  - No migration. Rolling back is safe: older releases ignore the variables.

<a id="multi-step-forms"></a>

- **Forms can be split into steps with page breaks (#2266).** In the form builder, **Add page break** (under the palette) adds a divider; drag it to where a step should start and give it a **Step title** and, optionally, a **Step description**. The public form then shows one step at a time, with **Back** and **Next**, a "Step 1 of 3" line that screen readers announce, and the browser's checks run on each step before **Next** moves on. The form is still sent once, at the end, and nothing is stored before that. Without JavaScript, and in editor previews, every step shows one after another. After a refused submission the form opens on the first step with an error. Conditions keep working across steps, and a step whose fields are all hidden by their conditions is skipped.

  A page break is a form field of type `page_break` (named `step_1`, `step_2`, …). It asks nothing: it is never required, takes no options, placeholder, default, range or condition, can't be named by a condition, and a field and a page break can't be changed into each other. Entries, the CSV export, notification emails, the `form.submitted` webhook and the autoresponder's tokens ignore it. Page breaks that leave the form with a single step change nothing: it renders exactly as before. A step holding only hidden fields joins the step before it.

  `GET /api/forms/:slug` adds a top-level `steps`: `[{"title", "description", "fields": [name]}]`, in form order. `fields` never lists a page break; a form with no page break is one step, and a closed form has `"steps": []`. The JS client types it as `FormSchema.steps` / `FormStep`.

  No migration. Add page breaks only once every node runs this release: a node on v1.14.0 to v1.15.x skips the unknown type and shows the form on one page (it still works, every answer kept), and releases before v1.14.0 fail to load a form with a type they don't know, so delete page breaks before rolling back that far. See [Split a form into steps](../forms.md#split-a-form-into-steps).

<a id="robots-txt-rules"></a>

- **Per-site robots.txt rules and AI crawler presets (#2469).** `/robots.txt` used to say `User-agent: *` / `Allow: /` on every site with no setting, so keeping a crawler out meant a CDN or proxy in front of Kiln. A site admin can now set it at **Configure → Outbound → robots.txt** (`/editor/robots-txt`):
  - **Block AI training** disallows `/` for `GPTBot`, `ClaudeBot`, `anthropic-ai`, `Google-Extended`, `Applebot-Extended`, `CCBot`, `meta-externalagent` and `Bytespider`.
  - **Also block AI search and assistants** adds `OAI-SearchBot`, `ChatGPT-User`, `Claude-SearchBot`, `Claude-User`, `PerplexityBot`, `Perplexity-User`, `meta-externalfetcher`, `DuckAssistBot` and `MistralAI-User`, and turns the training switch on with it. The lists live in code, so a release that learns a new AI crawler updates every site that has the switch on.
  - **Your rules**: one group per crawler token (or `*`), with Allow and Disallow paths. Paths start with `/`, are printable ASCII with no space or `#`, and may use `*` anywhere and `$` last. Up to 50 rules of 20+20 paths. A rule for a preset token is merged into one group that keeps `Disallow: /`.
  - **Order**: preset group, your rules, the `*` group (yours, or `Allow: /`), then the Sitemap lines. The page shows the file exactly as served.
  - **Never a 5xx.** If the rules can't be read, the site serves allow-all with `cache-control: no-store` and logs it, because crawlers read a failing robots.txt as "disallow everything". The page refuses Save until it can read the stored rules.
  - **Admin-only writes**; the row is world-readable, as the file is. Saves and resets are recorded as "Site setting changed". Not on JSON:API, GraphQL or MCP.
  - robots.txt is advice: use Blocked addresses to refuse a client, and bot budgets to limit its cost. See [robots.txt](../seo.md#opt-out-of-ai-crawlers) and [Keeping AI crawlers out](../geo.md#keeping-ai-crawlers-out).

<a id="overview-backup-setup-link"></a>

- **The Overview's quiet backup line links to the setup page (#3847).** While backups run and nothing alarms, the Overview's one-line backup summary (platform admins only) now checks the same four steps as the setup page (a schedule for every part, an off-site destination, a passed Test, a verified backup). Until all four are done it adds a **Finish setting up backups →** link to `/editor/backups/setup`. "Not now" on the off-site step lives only in the setup page's address, so a server that keeps backups on this machine only keeps the link. The check runs after the page loads, reading the destinations as the admin, with a 5-second timeout; if it is slow or fails, the line shows as before, without the link.

<a id="form-csv-challenge-column"></a>

- **The entries CSV export carries the human-verification outcome (part of #2503).** The form entries export has a new last column, `challenge`. It holds `passed`, `missing`, `wrong_host` or `unavailable`, the same outcome as the Entries tab's Verified/Held badge, and is empty for a form that asks for no check. It is appended after `submitted_at`, so scripts that read columns by position keep working; a script that checks the exact header needs updating ([upgrade note](#form-csv-challenge-header)). See [Read entries after a rename](../forms.md#read-entries-after-a-rename).

<a id="recaptcha-setup-warnings"></a>

- **Human verification: easier to spot a broken setup (part of #2508).**
  - **Wrong reCAPTCHA secret.** Google answers a wrong secret with the same code as a bad token, so every check was refused with nothing in the log. Now each node logs "Human verification (recaptcha): all N reCAPTCHA checks Google answered on this node in the current 5-minute window were refused as invalid …", naming `CHALLENGE_SECRET_KEY` and never the secret, once per 5-minute window. It only fires when every one of at least 20 checks was refused, and form checks count as well as sign-in and registration. Junk tokens a script posts to a public form, while no real visitor passes, can also raise it.
  - **System page.** A provider named in `CHALLENGE_PROVIDER` but missing `CHALLENGE_SITE_KEY` or its secret now shows "Selected (CHALLENGE_PROVIDER=…), but a site key or secret is missing" instead of "Installed as …, not selected".
  - **Doctor.** `mix kiln.plugins.doctor` fails when `CHALLENGE_PROVIDER` is not shaped like a provider id (for example `Bad Id!`). It used to pass, although Kiln ignores such a value.
  - See [Human verification](../human-verification.md#what-can-go-wrong).

<a id="resend-confirmation-email"></a>

- **Send a new confirmation email (#2607).** The confirmation email used to go out once, at sign-up, and its link lasts 3 days; after that the only way to confirm was a password reset. An applicant whose registration is waiting and whose address isn't confirmed now sees **Send a new confirmation email** on **Your account** (`/account`), next to **Reset your password to confirm it.** The new link works like the first one: it asks for the password they signed up with, and links sent earlier keep working until they expire.
  - Each address gets at most 3 of these an hour (`config :kiln_cms, KilnCMS.Accounts.AccountThrottle, confirmation_resend_mail_budget: 3`), counted separately from password-reset mail, and refusals are logged as `Suppressed a confirmation_resend mail`.
  - Nothing is sent to an account that is already confirmed, erased, held after a restore, or no longer waiting on a registration.
  - The confirmation email now ends "If you didn't create this account, you can ignore this email."
  - No migration, no env var. See [Confirmation emails sent again](../account-administration.md#confirmation-emails-sent-again).

<a id="plugin-health-check-api"></a>

- **A monitor can start a plugin health check itself, with `POST /api/security/plugin-health/check` (#3136).** `GET /api/security/plugin-health` never asks hex.pm or the notices feed, so after a deploy or restart each node answered `not_checked` until a platform administrator opened System or Security posture, or called `GET /api/security/posture`. The new call starts a forced check on the node that answers, in the background, and replies `202` at once with `{"version": 1, "state": …}`: `started`, `in_flight`, `floored`, `disabled` or `nothing_to_check`. The GET is unchanged and still never makes a request.
  - **How to use it.** Call the POST, then poll the GET on the same node until `state` is no longer `not_checked`, or until 90 seconds pass. After `floored`, the GET already holds this minute's answer. Each node keeps its own cache and the response names no node, so behind a load balancer, repeat the POST. See [Start a plugin health check](../api.md#start-a-plugin-health-check).
  - **The floor.** At most one forced check a minute per node, shared with **Check plugins now** on System. A call while a check is running joins it (`in_flight`).
  - **Who may call it.** A platform administrator with a bearer JWT or a `read_write` API key. A `read` or `draft_write` key gets a `403`, since the call makes the server send requests. While the console shares an origin with several organizations' sites (`KILN_CONSOLE_HOST` unset), it is refused too (ADR 0093); `GET /api/security/posture` still fills a cold cache there. No credential is a `401`. It sits behind the host site's admin allowlist and the `api` rate-limit bucket, like the GET.
  - **What it sends.** The same requests as **Check plugins now** ([data flows](../data-flows.md)): it tells hex.pm which plugins this server runs. Each call writes an `info` log line with the caller's user id and the answer. With `KILN_PLUGIN_HEALTH_CHECK` off it answers `disabled` and sends nothing.
  - No migration. The API clients don't wrap plugin health, so they are unchanged.

<a id="plugin-backup-destination-location"></a>

- **Plugin backup destinations can say where they write (#3118).** A plugin's backup destination adapter may now implement the optional `c:Kiln.BackupDestination.location/1` (kiln_plugin 1.8.0). It answers `{:ok, {namespace, segments}}`, the store's name and the path inside it as a list of folders, or `:unknown`. When it does, KilnCMS:
  - refuses a new destination of that kind that is, contains or sits inside another one of the same kind;
  - refuses an edit that would move a destination, holding destinations saved before the plugin upgrade to where they write from their first edit (an edit to settings the adapter can't place, where it answers `:unknown`, still goes through);
  - skips retention on such a destination while another of its kind overlaps it, or while a destination of another plugin's kind (enabled or not, its plugin installed or not), or one of its own kind that can't tell, is stored. The new reason is `destination_overlap_possible_plugin`, shown on the Destinations tab ("another plugin's destination, or one of this kind whose location can't be told, may write to the same place"), in the run log and in `bin/backup prune --json`'s `reason_code`. This can stop pruning that ran before: see [the upgrade note](#plugin-location-pruning-upgrade).
  - Destinations of Kiln's own kinds are never compared with a plugin's, and retention on them or on `BACKUP_RCLONE_REMOTE` never calls plugin code. With `BACKUP_RCLONE_REMOTE` set, a plugin's destination is still not pruned (`env_overlap_unknown`), and the remote still isn't while any plugin's destination is stored (`destination_unknown`).
  - `location/1` is called in-process with the settings only (`config.secrets` is empty) and must be pure. A raise, throw or exit, or an answer of any other shape, reads as `:unknown`, so a broken plugin can't break a save, a prune or the Destinations tab.
  - The key a destination's backups are recorded under is still computed from its settings, so adding `location/1` re-sends nothing.
  - **Plugin authors.** Require `{:kiln_plugin, "~> 1.8"}`. An adapter that already has a public `location/1` of its own should rename it: KilnCMS now calls it as this callback. Until kiln_plugin 1.8.0 is on Hex, `mix kiln.gen.plugin` on `main` writes a `"~> 1.8"` requirement that doesn't resolve. Kiln's own adapters' public `location/1` functions are renamed `place/1`. See [Where a backup destination writes](../plugin-extensibility.md#where-a-backup-destination-writes) and the SDK's [CHANGELOG](https://github.com/The-Verscienta/kiln_cms/blob/main/sdk/kiln_plugin/CHANGELOG.md).

<a id="held-entries-wrong-host-notice"></a>

- **The form builder points at held entries and the human-verification guide (part of #2503, part of #2508).** A headless site missing from `CHALLENGE_HOSTNAMES` has every submission it sends held in Spam with the reason `wrong_host`, and Spam, held entries included, is deleted after `spam_retention_days` (30 by default) with nothing said.
  - **Held-entries notice.** When Spam holds entries whose check was completed on a host this deployment doesn't serve, the Entries tab says how many above the list, whatever filter is selected, asks for the hostname to be added to `CHALLENGE_HOSTNAMES`, and links to [Review held submissions](../human-verification.md#review-held-submissions). No email or security event is sent.
  - **Help links.** The General tab's human-verification toggle links to [Public forms](../human-verification.md#public-forms), and on a form that asks for a check, a **Learn more** link beside the Entries tab's status filters opens Review held submissions.
  - **Interactive providers.** With a provider whose check visitors interact with (reCAPTCHA), the General tab adds "Visitors will tick a checkbox before sending. Without it, submissions are held in Spam for review."
  - **Re-read on save.** The builder reads again whether forms can ask for a check each time a settings tab is saved, so a page opened before the operator configured a provider no longer keeps the toggle unavailable.
  - No migration, no API change.

<a id="full-form-deactivate"></a>

- **Deactivate a full form from its Entries tab, and see when a time zone change moves a schedule (part of #3843).**
  - **Deactivate this form.** A form that has reached its Maximum entries keeps showing its fields, and visitors only learn it is full when they send it. While such a form is still active, its Entries tab says so and offers **Deactivate this form**. It turns the form off ("Form deactivated. It no longer shows its fields or takes entries. To say why, add a closed message on the General tab."). It needs the same permission as any other change to the form.
  - **Time zone notice.** Changing a form's Time zone keeps the clock times typed in Opens and Closes, so the moments the form opens and closes move. While the drafted zone differs from the saved one and Opens or Closes has a value, the General tab now says so before you save, naming the new zone. A zone still being typed, one the server doesn't know, shows nothing.
  - No migration. See [Open and close a form on a schedule](../forms.md#open-and-close-a-form-on-a-schedule) and [Limit how many entries a form takes](../forms.md#limit-how-many-entries-a-form-takes).

<a id="content-list-plugin-field-filters"></a>

- **Filter and sort the content list by plugin custom fields (#3412).** The content list's field filters, field sort and Columns picker now offer a plugin field type whose `graphql_kind/1` is a scalar. Before, no plugin field could be filtered, sorted or shown in the list.
  - **As a core type.** The field is offered as the core type its kind maps to: `:int` as an integer (Is, Greater than, At least, Less than, At most), `:float` as a float, `:boolean` as Yes/No, `:date` as a date (Is, From, Until), and `:string` or `:datetime` as text (Is, Contains). A `:datetime` plugin field is matched as text, because a plugin's date-time spelling is its own.
  - **Typed comparison.** The value typed is checked as that core type (an `:int` field refuses `ten`), and the comparison is the API's `custom_filter`, so `9` sorts and compares below `10`.
  - **Sort, columns, export.** Single-valued plugin fields of these kinds can also order the list, and can be shown as columns and exported.
  - **Not offered.** A plugin type with no `graphql_kind/1` (or one answering `:json`), and a plugin field that holds a list. Plugin authors: implement `graphql_kind/1` to get console filtering and sorting.
  - No migration, no setting.


## Changed

<a id="sftp-distinct-server-proof"></a>

- **A passing SFTP Test records the host key it verified, and a refused contact blocks pruning on two nested SFTP destinations until both pass a Test again (#3427).** Two SFTP destinations whose paths nest prune only when Kiln can tell they are different servers (#3200); this closes the two gaps ADR 0079 accepted in that proof. Neither was reported in practice.
  - **A Test proves only the key it ran under, from its start.** `last_tested_at` is now the moment the Test was requested, taken before the row is read, not when it finished, and a passing SFTP Test records the trusted fingerprint it connected under in `last_test_fingerprint` (`nil` for a failed Test or another kind). A Test still running when the other row's key was trusted no longer counts.
  - **A key change is seen by any contact.** A backup, a retention pass or a Test that the server refuses for offering another key stamps `host_key_refused_at` on the row, every time, not only on the hourly alert. Retention counts that stamp with the two trust times, so the pair is blocked and both rows show **Press Test on both destinations to let them prune.** until each passes a Test again. A refusal recorded while the row trusted a key since replaced is ignored. The row's **Not pruned:** text and the retention log line now say "… each has passed a Test of its trusted key since the later of the two was trusted, and since either last refused a contact".
  - **For developers.** `KilnCMS.Backups.DestinationConfig` gains the public attributes `last_test_fingerprint` and `host_key_refused_at`, the `:record_test_result` arguments `fingerprint` and `started_at`, and the action `:record_host_key_refused` (code interface `KilnCMS.Backups.record_backup_destination_host_key_refused/3`), which only the `:backups` system actor may call ([policy matrix](../policy-matrix.md)). `KilnCMS.Backups.destination_test_timeout/0` returns the Test timeout (30 s).
  - **Clock skew.** A Test's start, a trust and a refusal are stamped by the clocks of the nodes that did them; nodes whose clocks disagree can order them wrongly. Keep the nodes on NTP.
  - **Why a separate stamp.** ADR 0079 suggested clearing `last_test_ok` on a failing send. That would record a failed Test that never ran; a stamp of its own keeps the Test record truthful.
  - Upgrade behavior: [above](#sftp-distinct-server-proof-upgrade). See [Let two SFTP destinations on different servers both prune](../backups.md#let-two-sftp-destinations-on-different-servers-both-prune).

<a id="record-cards-cap-per-page"></a>

- **The cap of 10 open record cards is per page, not per field (#3252).** The plan for inline editing of related records (#2283) set the cap per parent form, to bound the LiveView's memory, but it shipped per field: each reference picker counted only its own cards, so a page with three fields that have "Let editors edit the related record here" could hold 30. Each picker already reported its open cards to the editor (#3582); the editor now keeps a count per picker and tells each one how many the others hold, and a picker refuses an 11th card on the page with the existing *Close a record before opening another.* A record made with **Add new** opens its card only while the page is under the cap. A field hidden by a condition stays on the page with its cards, so they still count; a field removed from the content type stops counting.

<a id="record-cards-restore-reload-refused"></a>

- **Restore and Reload latest wait until the record cards are saved or discarded (#3254).** A version restore and the edit conflict's **Reload latest** replace the parent's form while each record card keeps its own state, so a reference they took out of a field would also close its card and lose the edits in it, with no prompt. While any card has unsaved edits, **Restore**, **Restore this version** and **Reload latest** (on the "Someone else saved changes" banner and on the restored-from-trash banner) now leave the page as it is and say *Save or discard the changes to the related records first.* The Restore buttons stay enabled; the message comes on the click. An open card with no unsaved edits stays open through a restore or reload whose form still links its record. Unlike Save, publish and Move to trash, these actions don't save the cards first: they discard the parent's own edits, and refusing is the same choice the editor already makes for removing a row with a dirty card. The draft autosave still writes the parent only and leaves a dirty card's edits in place.

<a id="search-gate-server-timing"></a>

- **`GET /api/search` times the term-evidence gate as its own `gate` metric, and `fuzzy` no longer includes it (#3760).** When a section's keyword leg finds nothing and the gate is on (`SEARCH_TERM_GATE`, `KilnCMS.Search.term_gate/0`), the fuzzy step first asks the gate whether the query is junk or a typo. Its time used to count toward `fuzzy;dur`, so a slow gate and a slow trigram read looked the same: one production install saw `fuzzy` at 1.3 s for a nonsense query and could not tell which half it was.
  - **New metric.** `Server-Timing` now sends `gate;dur=…` right after `fuzzy`, summed over the sections that ran the gate, and only when at least one did. `KilnCMS.Search.global_report/2` reports the same time as `timings[:gate]`.
  - **Changed meaning.** `fuzzy;dur` and `timings[:fuzzy]` are now the trigram reads alone. A dashboard or script that compares `fuzzy` across this upgrade will see it drop with no work saved; add `gate` to the new figure to compare like with like.
  - **Not a leg.** The gate is never listed in `incomplete` (or `report.partial`), and a deadline that cuts the fuzzy step loses the gate's time with it, as it always lost fuzzy's.
  - No migration, no setting.

<a id="compound-prefilter-whole-span"></a>

- **The alias and compound search legs check a row's stored names before unpacking its custom fields, and the compound check needs every word of a rewrite (#3760).** Both legs match a record by a flagged name field, with one `EXISTS` per field that unpacks `custom_fields`; a cheap check on the row's stored name lexemes is meant to skip rows first.
  - **The check now runs first.** With two or more flagged name fields, the generated SQL put it after the `EXISTS`, so every row ran every per-field match and the check never ran. On one production install with three flagged fields, a compound read over 2,000 herbs took about 0.5 s and matched nothing; the alias leg had the same shape. Both now test the stored names first.
  - **The compound check is stricter.** It used to pass a row holding any one lexeme of any rewrite, which on a catalog of short pinyin syllables is most rows. A row now passes only if it holds every lexeme of at least one rewrite, and the title half rechecks the title the same way, before the phrase match. The check is built once per query, not per row. A rewrite of one lexeme (`huang qi` joined to `huangqi`) filters as before.
  - **Narrower in one case (compound leg).** A custom field flagged both `searchable` and `names_record` is stored once, wherever its text first appears. When its value equals the record's SEO title, SEO description, SEO keywords, excerpt, one of its blocks' text, or an earlier `searchable` field that is not a name, or when a `SearchableFields` extractor rewrites it, or (an Entry) its own type leaves a same-named field unflagged, the text is not among the record's stored names. Before, such a record could still pass the check through another of its names sharing a word with the rewrite; now the compound leg does not find it by that name. The keyword legs still find it by the repeated text. See [search-roadmap.md](../search-roadmap.md) ("Custom fields").
  - No migration, no setting, nothing to re-index.

<a id="custom-field-definitions-cached"></a>

- **Custom-field filters and sorts read field definitions from a per-site cache (#2357).** Every request with `custom_filter` or `custom_sort` used to read the field registry first, even an anonymous typo that ends in a 400. `KilnCMS.CMS.CustomFieldRegistry` now caches the definitions per site and type for 5 minutes, and `CustomFieldQuery` reads through it, so JSON:API, GraphQL, MCP, search sorting and the code interface all use it.
  - Every field or type create, update or delete clears it on every node after commit (`Cache.bust_type_registry/1`), so the next request sees the change.
  - Which private or hidden fields a caller may name is still decided per request; the cached definitions are read as the system actor and are the same for everyone.
  - Tenant-less reads and unknown type ids and names are not cached. A type name this node's registry doesn't hold yet (a type just created on another node) is read by name, so it is found at once.
  - Nothing to configure, no migration.

<a id="feed-relay-paced-fan-out"></a>

- **The change feed's relay paces its local fan-out (#2083).** #2327 moved the feed's send loop off the publisher, but a broadcast still made every subscriber runnable at once, and the publisher's remaining work waited behind them: with 10,000 subscribers, publish p95 stayed about four times the 0-subscriber figure. `KilnCMS.Delivery.Feed.Relay` now sends to at most 1,000 subscribers at a time with a 1 ms pause between chunks.
  - Topics with up to 1,000 subscribers are unchanged.
  - With 10,000, the last subscriber hears an event nine pauses (about 10–20 ms) later, and other sites in the same relay partition wait for that fan-out.
  - Optional tuning: `config :kiln_cms, KilnCMS.Delivery.Feed.Relay, chunk_size: …, pause_ms: …`. No migration.
  - The live-blog benchmark has not been re-run against this change yet; see [Benchmarks](../benchmarks.md).

<a id="federation-follower-inbox-indexes"></a>

- **`federation_followers` is indexed by inbox (#3187).** Since #2753, settling a delivery to a shared inbox reads every follower at that inbox (`Follower :at_inbox`, an OR over `shared_inbox_uri` and `inbox_uri`), which scanned the site's followers. Two indexes, `(org_id, shared_inbox_uri)` and `(org_id, inbox_uri)`, are added by an additive migration that builds them concurrently. A build that fails or is cancelled leaves an `INVALID` index; `docs/releasing.md` covers dropping it and rerunning. No config or API change.

<a id="role-display-polish"></a>

- **Role display polish (#2364).** Since #2142 every role surface leads with one tier badge. Four older pieces repeated it or fell short:
  - **Team**: platform admins' rows no longer carry a *Site admin* badge next to "On this site: Admin" and its note.
  - **Accounts → an account → Temporary role**: with a live grant, the panel no longer repeats the header's line. It says the grant ends on its own, and that extending it or changing the role means ending it and granting a new one.
  - **Accounts → an account → Sites**: an account with no memberships shows **On the default site:** with the tier it holds there, the same decision the policies make.
  - **Accounts → Standing role** filter: a hint reads "Matches the stored role; a temporary grant doesn't count."

  Display only: no role, policy or stored value changes. See [account administration](../account-administration.md).

<a id="breached-password-hints"></a>

- **Breached-password hints and an inert policy page (#2410).** When the breached-password check is on, a one-line hint appears under the new-password box. On `/register`, and when a new account accepts an editor or viewer invitation, it says such a password may be flagged; on the reset-link form, an admin invitation and the takeover of an unconfirmed account, it says the password may be flagged or refused. The text depends only on the form and reveals nothing about the account or the password.
  - The Password policy page's **Block** option says a temporary administrator grant counts.
  - With `BREACHED_PASSWORD_CHECK=false` the page's menu, checkbox, **Save** and **Use the default** are disabled, and a save or reset sent anyway is refused.
  - **Operators on several nodes:** the warning shown after registering or resetting a password is held on one node for ten minutes; turn on session affinity to keep it ([docs/deploy.md](../deploy.md)).

<a id="form-slug-change-warning"></a>

- **The form builder warns before a slug change breaks a shared form link (#2339).** Since #2138 `/forms/<slug>` is a shareable page, and changing the slug silently stopped the old address answering. The Slug input now says that changing it changes the form's public address, embed code and API path, and that Kiln does not redirect the old one. Saving a new slug on an active form says which address stopped working and names the new one. A real redirect from the old slug is a follow-up: it needs a record of a form's earlier slugs.

<a id="graphql-customfilter-complexity"></a>

- **GraphQL prices `customFilter` (#2446).** `customWhere` conditions cost 5 each; `customFilter`, including its `_or`/`_and`/`_not` groups of up to 50 members, was free. Each `customFilter` key (custom fields, `x.link.y` edges and relationship names) now costs 5, wherever it appears; one key with several operators pays once, and `_native` is free, as `filter:` is. Relationship lists that take a filtered read (`relatedPosts`, a category's `posts`, a media item's `featuredPosts`) now price both arguments, once per parent row. See the upgrade note above and [Query cost](../headless-graphql-api.md).

<a id="invitation-sender-budget"></a>

- **A per-sender invitation budget (#2451).** Besides the existing per-address budget (5 an hour), each person can send 30 invitations per mail window (1 hour), sends and resends together, whatever the addresses (`KilnCMS.Accounts.AccountThrottle.allow_invitation_from?/1`, bucket `mail:invitation_sender`). It bounds what one account, a site admin's included, can make the instance mail out, and applies to platform admins too. A refusal is `InvitationRefused` reason `:sender_budget`; Registrations and Team show "You've sent too many invitations in the last hour. Try again later." Change it with `config :kiln_cms, KilnCMS.Accounts.AccountThrottle, invitation_sender_budget: 30`; there is no environment variable. Stored in the throttle store: no migration.

<a id="takedown-copy-2474"></a>

- **Unpublishing on go-live reads as a request for editors who may not publish (#2474).** Since #2472, unpublishing needs publish rights, but the content editor's Release panel still offered "Unpublish on go-live" to every editor. The option stays, because release go-live is admin-only and the item is a request an admin carries out. For an editor who may not publish, the option now reads "Ask an admin to unpublish on go-live", and the queued item says "Takedown requested. An admin unpublishes this when they take the release live." Admins, and editors with Team → Publishing on, see the old wording. The Team → Publishing card's "off" text now says "Editors submit their work for review, and an admin publishes it or takes it down." The calendar's drag handle was gated earlier, in #2916. No upgrade steps.

<a id="form-retention-follow-ups"></a>

- **Form retention follow-ups (#3813, #2265).**
  - **The retention prune deletes in batches.** `FormSubmission` `:prune_expired` deletes up to 1,000 entries per transaction until none are due. A first run over years of entries no longer risks the Repo timeout rolling the whole delete back every day: committed batches stay deleted and the next run carries on. Each form still gets one `form_entries_deleted` security event per run, now written after the batches with their sum, and also when a batch fails part-way. Because the batches commit first, a node that dies mid-run, or an event that fails to write, leaves those deletions without their event; the second case is logged as a warning with the count.
  - **A full form keeps an entry in spam.** **Mark as reviewed** on a spam entry is refused while the form holds **Maximum entries**, so re-marking can no longer take a form past its limit. The Entries tab says *This form already holds its maximum number of entries, so 1 entry stays in spam.* Entries that are already new or reviewed are unaffected, and the per-address limit never holds an entry in spam.
  - **With the retention job turned off, the console says so.** With `KILN_FORM_RETENTION_CRON=false`, entries no longer show a *Deleted on* date they will not keep. The Entries tab, the form's Keep entries and Form settings say the daily job is turned off and nothing is deleted until it is turned back on.
  - **An inactive form with a closed message shows its address** in the form builder's header, since its page answers with the message.
  - **The erasure address stays out of debug logs.** `erase` is added to `:filter_parameters`.
  - **Learn more** links go from Availability, Keep entries, Keep form entries and Erase a visitor's entries to docs/forms.md.
  - **Decided against:** an automatic CSV export before retention deletes entries, and erasing form entries with a user account. See [ADR 0110](../decisions/0110-form-retention-is-its-own-subsystem-with-a-cutoff-free-action-and-exports-and-account-erasure-stay-out-of-it.md).
  - No migration; nothing to do on upgrade.

<a id="plugin-health-not-checked"></a>

- **Plugin health says what it checked (#2567).** With plugin checks turned off, System → Plugins used to show Hex plugins as **Unknown** and git or path plugins as **Can't verify**. Both now show **Not checked**, because nothing was asked. A plugin whose `kiln_plugin` requirement this Kiln doesn't meet still shows **Incompatible with this Kiln**, since that check needs no request. The API's `overall` is unchanged.
  - With the security notices feed off (`KILN_SECURITY_NOTICES_URL=false`, or a fork or mirror whose update feed is its own site), the **Installed plugins** posture line used to say "No installed plugin has a known security notice or SDK problem." even though no notices feed was read. It now says only what was checked. On System, the Plugins state line names `KILN_SECURITY_NOTICES_URL`, so a fork knows why it has no notices. Nothing is logged at boot.

<a id="backup-prune-destination-plan"></a>

- **`bin/backup prune` lists what each destination would delete (#3456, #3457, #3459).** `bin/backup prune` now answers "what would go off-site?" as well as "what would go here?". For every destination whose pruning is on, it runs the destination's retention as a dry run: the same overlap checks, listing and ownership rule (only what this backup directory's in-app backups sent there) a backup's prune step applies. It prints the units that would go, deleting nothing and marking nothing pruned in History. Each listing has the 10-minute limit a backup gives it, and destinations are listed one after another. A destination that can't be listed is reported on its own line and the command exits 1 (`destination_plan_failed`). The JSON keys are additive (`destinations[].would_delete`, `kept`, `error`). Separately, a report that can't be made (an invalid `BACKUP_KEEP_DAYS`, an unreadable History) still exits 1 with the reason, but no longer fires the retention-skipped alert: that alert is now only for a backup's own prune step.
  - Added: `bin/backup prune` / `mix kiln.backup.prune` list, for each destination whose pruning is on, what that destination's retention would delete (`would_delete`, `kept`, `error` per destination in `--json`), from a dry run of the destination's own retention that deletes nothing. Blocked and off destinations aren't listed. A destination whose listing fails or times out exits 1 with `destination_plan_failed`. (#3456)
  - Fixed: a retention dry run that can't plan (`bin/backup prune`, or `Retention.run(dir, dry_run: true)` over rpc) no longer logs "Backup retention skipped" at error level or raises `kiln_cms_backups_retention_skipped_count`, so an operator's report no longer reads as a failed prune on dashboards and alerts. (#3457)
  - Changed (internal): the Destinations tab and `bin/backup prune` work out each destination's pruning state with one function, `Retention.prune_states/2`. (#3459)
  - **Upgrade note:** if you alerted on `kiln_cms_backups_retention_skipped_count` to catch failed `bin/backup prune` runs, check the command's exit code instead.

<a id="ai-crawler-class-2469"></a>

- **Three more AI crawlers are classified as such (#2469).** Each token the robots.txt presets name that a request can carry is now in `KilnCMS.BotClass`'s AI crawler list. `DuckAssistBot` was an "other bot" (150 a minute by default) and is now an AI crawler (300). `meta-externalfetcher` and `MistralAI-User` were counted as browsers; their default stays 300, but a site that lowered **AI crawlers (%)** now applies it to them. `kiln_cms_delivery_client_class_count` moves their requests to `class="ai_crawler"`. No migration; rolling the pin back is safe. See [bot-budgets.md](../bot-budgets.md#upgrading).

<a id="backup-prune-concurrent-dry-runs"></a>

- **`bin/backup prune` lists destinations up to four at a time under one deadline (#3845).** `bin/backup prune` lists the destinations whose pruning is on up to four at a time, so several slow stores no longer add up to N × 10 minutes. The whole report has one 10-minute deadline. A destination still being listed then is stopped, and its `error.code` is `timed_out`; one whose dry run crashes reports `crashed`. Either exits 1 with `destination_plan_failed`, as other dry-run failures do. Destinations are reported in the same order as before.

<a id="plugin-unread-markers"></a>

- **Plugins: unread is no longer "none" (#3846).** System's plugin list and `mix kiln.plugins.list` read each plugin's callbacks under a one-second deadline. Before, only `security_checks/0` was bounded (#3812). A plugin whose checks overran it or crashed was listed with no security checks, as if it had none, and a slow `name/0`, `domains/0`, `blocks/0` or any other manifest callback could still hang the page. Now each plugin's whole manifest is read in a process of its own:
  - If only its security checks can't be read, the plugin is listed as usual with "Security checks: couldn't be read".
  - If anything else fails, the plugin is listed under its module name as "Couldn't be read", with nothing it adds.
  - Each such plugin is logged once per node.

  `mix kiln.plugins.doctor` names plugins the same way: a `name/0` that blocks or fails names the plugin by its module. Log lines a plugin writes while being read now keep the request's `request_id`. The Security posture report's "checks could not be read" warning is logged once per plugin per node, not on every report: the report itself still shows the line every time.

  Developers: `KilnCMS.Security.Posture.Registry.of_plugins/2` now answers `{plugin, checks, :ok | {:unread, :timeout | :crashed}}` triples, not pairs. Each plugin manifest gains `security_checks_unread` and `unread` (each `nil | :timeout | :crashed`), and `Kiln.Plugins.manifests/1` takes `timeout:`. The plugin SDK is unchanged.

<a id="erasure-account-ref-indexes"></a>

- **Faster erasing registration rejections (#2526, #3009).** When a site is set to erase unconfirmed applicants it rejects, Kiln first checks that the account is nothing but that application. It asks about 28 tables "does anything here point at this account?" while holding the account's row lock. Most of those columns had no index, and the account being erased normally has no rows anywhere, so each question read its table to the end. On a large site that made the rejection slow and held the account's other writers waiting. Every column the check reads now has an index that it leads, with no site column in front, because the lookup names no site. Each question is now an index probe. A CI test fails if a new blocking column is added without one. `newsletter_subscribers.user_id`, which every erasure and the erasure backfill delete by, gets the same treatment. The indexes are built concurrently, so upgrading does not block writes; see [the upgrade note](#erasure-account-ref-indexes-upgrade) for retrying a failed build.

<a id="autoresponder-refusals-translated"></a>

- **Autoresponder refusals in the admin's language (#2561).** Admins using the console in French or Spanish saw the autoresponder's refusals in English: the flash when a field the Confirmations template uses can't be deleted, and the Confirmations tab's refusal of a blank or unknown-token template. They are now translated, and the token names in them are kept as written. Under its list of tokens, the Confirmations tab now says "Renaming a field updates its token here; a field used here can't be deleted while confirmations are on." See [Delete a field the autoresponder uses](../forms.md#delete-a-field-the-autoresponder-uses).

<a id="branding-errors-on-fields"></a>

- **Branding errors sit on their fields (#2581).** A Branding save that Kiln refuses (an X username like `@kiln-cms` or `https://x.com/home`, a logo on an `http://` address, a colour it can't read) used to name the column in an error banner at the top of the page. Now each message appears under the field it is about. The values you typed stay in the form and nothing is saved until you fix them. The X username field is also checked as you type, and its hint reads "Your handle, like @kilncms, or your profile link from x.com."
  - If the site's **Code injection** head HTML still has a hand-added `<meta name="twitter:site">` tag, every page would carry two. While a username is set, Branding now shows a warning under the field with a link to Code injection. Delete the tag there.
  - Nothing changes for the API or for sites without such a tag. See [What can go wrong](../seo.md#what-can-go-wrong).

<a id="restore-conflict-current-state"></a>

- **Restore conflicts name the document's current state (#2618).** When `POST /api/content/:type/:id/revisions/:version_id/restore` loses a race with another write, its `409 invalid_state_transition` error now carries `meta`: `{"current_state": "<state>", "resource": "<resource>"}`. `current_state` is the document's workflow state read again as the caller after the refusal, so it matches what a `GET` would return. `resource` matches the value on every other `StaleRecord` conflict. The JS client exposes it as `KilnConflictError.currentState` and the Elixir client as `KilnClient.Error.current_state/1`; neither needs an upgrade. A document trashed during the race still answers `404` with no `meta`, and `403` and `422` are unchanged. The response is additive: no client changes are needed.
  - In the editor, a restore refused because someone changed the content now says so ("Someone changed this content after you opened it, so the version wasn't restored. Reload latest, then restore again.") instead of the save conflict's message. The conflict banner and paused saving are unchanged.

<a id="backup-age-files-recognised"></a>

- **Encrypted backup files are recognised, ahead of encryption (part of #3824, #2224).** Kiln still writes every backup in plaintext. This release teaches each part of Kiln that reads backup files what an encrypted one looks like:
  - An encrypted file is the plaintext name with `.age` added: `kiln-db-<stamp>.dump.age`, `kiln-media-<stamp>.tar.gz.age`, `kiln-media-<stamp>.partNN.tar.gz.age`. Sidecar names don't change; their lines list the `.age` files, and the checksums are of the encrypted bytes.
  - Manifest entries may carry `"encrypted": true` and `"key_ids"` (full `sha256:` key ids). History records both.
  - `bin/backup verify` checks an encrypted dump's checksum and sidecar and reports its listing as skipped ("encrypted: listing needs the key"), not failed. `scripts/backup.sh verify` checks encrypted sets by their sidecar, and fails one without a sidecar.
  - Retention and `scripts/backup.sh prune` age, keep and delete `.age` files with their stamp's backup, on the same rules as plaintext. When a stamp holds both a plaintext and an `.age` copy, the backup counts as complete if either copy is whole, so an extra copy never costs it its protection; History imports such a stamp as failed. On a destination, retention deletes only files matching what the backup's run sent.
  - The restore preflight and `scripts/restore.sh` refuse an encrypted file (restore.sh after checking it against its sidecar) and print the `age -d` command to decrypt it first.
  - Upgrade behavior: [above](#backup-age-files-upgrade). See [Encrypted backup files: what this release already reads](../backups.md#encrypted-backup-files-what-this-release-already-reads).

<a id="form-limit-email-stored"></a>

- **The per-address limit counts a stored address (part of #3843).** Every form entry now records the address the **Maximum entries per email address** limit counts it under: its first filled email field in form order, trimmed and lowercased. It is stored whether or not the form has a limit, so a limit added later counts the entries already there.
  - **Changing a form's fields no longer moves old entries to another address.** Before, a new submission was matched against older entries' values under the same field name. Now it is matched against each entry's own recorded address, so on a form with two email fields an old entry counts under its first filled one only.
  - **Faster.** The count reads a partial index, so a submission no longer reads every entry of the form. Entries without a stored address (written by the previous release during a rolling deploy, or after a rollback) are still counted on their data.
  - The address is internal: not in the API, the CSV export or the Entries tab, and it goes with the entry on deletion, retention or erasure.
  - Upgrading runs a backfill: see [the upgrade note](#form-limit-email-upgrade) and [How Maximum entries per email address counts](../forms.md#how-maximum-entries-per-email-address-counts).

<a id="filter-parameters-plugin-fields"></a>

- **Kiln's filter list moved, and plugin providers' token fields are filtered (part of #2508).** Phoenix compiles `:filter_parameters` when it starts, before the plugins are loaded, so a plugin human-verification provider's `response_field` could only be warned about at boot, never filtered. Kiln's list is now `config :kiln_cms, :filter_parameters`, and `config :phoenix, :filter_parameters` is `nil` in core's config. At boot, with the plugins loaded, Kiln compiles its list, every provider's response field and any credential key it misses into Phoenix's key, so the request log filters a plugin provider's token from the first request.
  - To extend the filter, set `config :kiln_cms, :filter_parameters` (copy the list and add to it). A `{:keep, _}` list is left as it is.
  - An overlay that sets Phoenix's key itself keeps its own list, unextended, and gets boot warnings, including the new `filter_parameters_kiln`: see [the upgrade note](#filter-parameters-overlay-upgrade) and [Params, socket connects and LiveView mounts](../observability.md#params-socket-connects-and-liveview-mounts).

<a id="filter-parameters-email"></a>

- **Email addresses are kept out of request and LiveView logs (part of #3843).** `email` is now in the parameter filter, so a form's email field, sign-in's `user[email]` and the API's `email` show as `[FILTERED]`. Phoenix matches filter entries by substring, so every parameter whose name contains `email` is masked too: `notify_emails`, `email_verified`, `work_email` and the like. This is privacy hardening, not a fix for an advisory. A project overlay with its own `config :phoenix, :filter_parameters` doesn't get it until it moves or adds to that list ([upgrade note](#filter-parameters-overlay-upgrade)).

<a id="console-flash-no-ash-prefix"></a>

- **Console flashes show the refusal itself, in the admin's language (#3859).** A flash built from a refused value used to read like `Invalid value provided for <field>: must be later than the opening time` with a `Value: …` line, in English whatever the admin's language. It now shows the field's label as the page shows it, then the refusal's own message, translated through the `errors` domain with its placeholders filled and ending in one period: "Closes: must be later than the opening time." This changes the wording of every console flash that reports a refused value, on every page that uses `ash_error_message/2`: the form builder, settings pages such as robots.txt and security.txt, Team, Accounts, Setup and the workflow messages.
  - Pages pass translated labels, so a flash for two refused fields still says which is which ("Display name: is invalid."). A page that passes none shows the attribute's name humanised ("Granted role expires at: …"), and a publish gate's refusal shows its sentence alone. Messages a validation already translated pass through as they are. Other errors, and a refusal without a message, read as before.
  - A test or script that matches the old prefix or a lowercase first letter needs updating. No API change: JSON:API and GraphQL errors are unchanged.

<a id="form-cache-bust-once"></a>

- **One cache bust per field reorder or form duplicate (part of #2503).** Each write to a form field cleared the site's cached delivery pages, a prefix walk of the site's payloads on every node, so dragging 20 fields into a new order meant up to 20 walks per node, and so did duplicating a 20-field form. Both now clear the cache once, after the change commits, and not at all if it rolls back. A single field's edit still clears it once.

<a id="image-fetch-build-args"></a>

- **Tune the image build's download retries, and see them in CI (#2805).** The Dockerfile wraps the steps that fetch release assets (the precompiled NIFs, vix's libvips, the tailwind and esbuild binaries) in `rel/docker/retry_download.sh`. That script reads `KILN_FETCH_ATTEMPTS` (attempts in all, default 5) and `KILN_FETCH_BACKOFF` (first wait in seconds, doubling, default 15), and both are now builder-stage build args: `docker build --build-arg KILN_FETCH_ATTEMPTS=3 --build-arg KILN_FETCH_BACKOFF=10 .`.
  - If you pass neither, nothing changes: the defaults are the script's, and a build reuses the same cached layers as before. `KILN_FETCH_ATTEMPTS=1` turns retries off. The runtime image carries neither variable. Changing either one rebuilds every layer from the dependency compile on.
  - Each retry already printed a `::warning::` line, but BuildKit's line prefix kept GitHub from reading it. CI's image job and the release workflow now read the build's record back (`docker buildx history logs`, through `rel/docker/fetch_warnings.sh`) and show each retry as an "Image build retried a download" annotation, including when the build fails or times out. Neither workflow passes the build args.
  - No upgrade action. See [Building the image](../deploy.md#building-the-image).

<a id="legacy-job-args-removed"></a>

- **Legacy job shapes are no longer read (#3445).** Since 1.11 (#2992), form notification and autoresponder jobs carry the submission's id and read the submission when they run, and since 1.12 automation jobs carry the event payload sealed. Until now, the workers still read the older shapes (the submitted `data` and the autoresponder's `to` address in the job, or the automation payload in the clear) so that jobs queued before an upgrade still ran. That reading is removed.
  - **Form mail.** A form mail job in the old shape is now cancelled unsent. It is not completed: completing it would leave no trace that the mail never went out. It is listed as a delivery failure on `/editor/mail` (platform admins) with the reason "queued by a release before 1.11".
  - **Automation.** An automation job in the old shape is cancelled without running its rule, with the reason "event payload not available".
  - **The job's data.** Either way, the data in the job is dropped from its row. The `data`, `to` and `payload` keys stay registered in `KilnCMS.Jobs.PrivateArgs`, so the daily scrub and the Sentry filter still cover rows that hold them.
  - `docs/releasing.md` now covers job args as an expand/contract step. Upgrade path: [upgrade note](#legacy-job-args-removed-upgrade).


## Fixed

<a id="name-terms-split-needs-one-name"></a>

- **Search splits a query word into a name only when one name holds the parts side by side, in that order (#3760, #3779).** The compound leg finds a record whose name the query writes spaced or joined differently. `KilnCMS.Search.NameTerms` rewrites the query against the site's name words, taken from each published title and each value of a field flagged `names_record`. A split such as `xiaoyaosan` → `xiao yao san` was kept whenever every part was a name word. On a catalog of pinyin names, syllables such as `hua`, `ng`, `pa`, `in`, `low` and `er` are all name words, so ordinary queries split into rewrites no record can match: `huang qi` became `hua ng qi`, and `lower back pain with cold` gave `low er back pain with cold` and `lower back pa in with cold`. Each such query ran the compound leg for nothing.
  - **The rule.** A split is kept only when one name (a title, one flagged value, or one item of a flagged list) holds the parts as adjacent words, in order: `huangqi` splits when some record is named "Huang Qi", not when one is named "Huang Lian" and another "Bu Qi", and not from "Qi Huang". No run of words crosses from a title into a field, or from one list item into the next. A flagged value holding a line break is still one name.
  - **Joins are unchanged.** `he gu` → `hegu` still needs only `hegu` to be a word of some name.
  - **Narrower in one case.** The compound leg matches a split by phrase after stemming and stop-word removal, so it would have found `milk vetch` in "Milk Vetches" or `bai in zhu` in "Bai of Zhu". The new rule refuses those splits, because no name holds those exact words. The title and alias legs still find such records by the spelling the name uses.
  - **Larger dictionary.** The dictionary now holds each name's runs of two and three adjacent words as well as its words. On 2,000 records with a title and three flagged fields it grew from 2,330 entries (about 124 KB) to 12,490 (about 775 KB) and built in about 26 ms. It is cached per site for 5 minutes, as before.
  - No migration, no setting, nothing to re-index.

<a id="record-cards-autosave-after-stopped-cascade"></a>

- **Text waiting for the autosave is saved after a record card stops a save or publish (#3251).** Before a save, publish or Move to trash, the editor saves each record card with unsaved edits and cancels the page's pending autosave so it can't write the parent halfway through. When a card failed and stopped the run, the autosave stayed cancelled, and the page's waiting text was not saved until the next keystroke. A stopped run now restarts the autosave timer when the page still had text waiting, and leaves a page with nothing waiting as it was.

<a id="webhook-row-action-names"></a>

- **Webhook row actions name their endpoint (#2331).** Each endpoint row's Ping, Disable/Enable, Edit, Rotate secret, Delete and Reveal/Hide URL buttons on `/editor/webhooks` now has an accessible name that starts with the button's visible label and ends with the endpoint's masked URL, for example "Delete webhook https://hooks.example/…/Zq9x". Before, every row's Delete was announced as "Delete webhook", and the other buttons only as their visible text.

<a id="clipboard-copy-refused"></a>

- **A refused copy is reported (#2348).** Copy buttons (webhook signing secret, form embed code, media URL, mail DNS records, SEO links) did nothing when the browser refused the clipboard. The `Clipboard` hook now falls back to the browser's older copy command, which also works on plain HTTP. If that fails too, it selects the text on screen and a flash says to press Ctrl+C (⌘C on a Mac); every LiveView answers it through `KilnCMSWeb.ClipboardFeedback`. A new Copy button can name its on-screen text with `data-clipboard-select` when the automatic lookup wouldn't find it.

<a id="magic-link-no-js-and-autocomplete"></a>

- **The sign-in page's magic-link request (#2684, #2388).**
  - **Without JavaScript**, posting the magic-link request form raised a server error for every address. It now redirects to `/sign-in` with the form's own message. Known and unknown addresses, and a refused request, all get the same answer.
  - **The magic-link email box** now has `autocomplete="email"`, so browsers and password managers can fill it. The auth library offers no setting for it, so Kiln draws the sign-in component and the magic-link form from its own copies (`KilnCMSWeb.AuthSignIn`, `KilnCMSWeb.AuthMagicLinkForm`), held to upstream's output by parity tests.
  - No env vars, no migration.

<a id="federation-accept-personal-inbox"></a>

- **A Follow's Accept goes to the follower's personal inbox (#3186).** Since #2753, the Accept was sent to the follower's sharedInbox when its server published one. It is addressed to one actor, so it now goes to that actor's inbox, as Mastodon does; a server that routes only public activities through its shared inbox could drop it and leave the follow pending. The ledger row keeps `follower_id`, and publishes still use the shared inbox. No migration.

<a id="record-card-cascade-fixes"></a>

- **Record cards and the parent's Save (#3247, #3248, #3249, #3250, #3253).** When Save, a workflow step, Move to trash or a publish dialog first saves the record cards:
  - an error after cards were saved ends with "Also saved N related records." (#3247);
  - the parent's autosave waits for the cards instead of firing mid-cascade (#3248);
  - a dirty card that is no longer open no longer holds Save for 20 s (#3249);
  - the parent is saved with what was typed while the cards saved, a second Save uses the newer form, and any other click says "Still saving the related records. Try again when they are done." (#3250);
  - a dropdown reference field whose change is refused snaps back to the record it holds (#3253).
  - No upgrade steps, environment variables or breaking changes.

<a id="error-page-theme-nonce"></a>

- **Error pages follow the visitor's theme on three more pipelines (#3267).** An error raised while serving `/preview/:token`, `/forms/:slug/embed` or the API explorer was rendered under a Content-Security-Policy with no nonce, which blocked the root layout's theme script, so the page always rendered light. Those pipelines now carry a per-request nonce, as every other page does. No `'unsafe-inline'` was added, and the shared-cacheable embed page still carries no nonce.

<a id="image-transform-docs-current"></a>

- **Image-transform docs describe who signs (#3698).** Kiln's stock templates sign no image-transform URLs; they serve the stored variants. A signed URL comes from a theme or overlay that renders `KilnCMSWeb.MediaComponents.transform_img/1` or calls `KilnCMS.Media.ImageTransform.url/2`. The `ImageTransform` docs, the `KILN_IMAGE_TRANSFORM_KEY` comment in `config/runtime/media.exs`, its row in the environment-variables reference and the media-pipeline guide now say so, and the `KilnCMS.Provenance.Settings` moduledoc names the `public_key_pem` attribute, not a function.

<a id="webhook-endpoint-request-org"></a>

- **Webhook endpoint writes stay in the request's site (#2385).** `update_webhook_endpoint`, `destroy_webhook_endpoint` and `rotate_webhook_secret` now refuse an endpoint outside the request's site ("is not a webhook endpoint of this site"). Releases compile strict tenancy and were not affected; this closes the gap for builds compiled with `strict_tenancy: false`, where an endpoint read without a tenant could be written by an admin of the default site. Code callers should read an endpoint with `tenant:` and pass the same `tenant:` to the write. See [Calling the endpoint actions from code](../webhooks.md#calling-the-endpoint-actions-from-code).

<a id="role-eviction-after-commit"></a>

- **A rolled-back role edit no longer signs anyone out (#2439).** Editing a custom role signs its members out so their sessions pick up the change. That sign-out ran at once, even inside a transaction that then rolled back — a field-grants dry run, or an import that failed part way. It now waits for the commit inside such a transaction; everywhere else, the Team page included, it still runs at once.

<a id="plugin-code-blocks-focusable"></a>

- **Code blocks inside plugin blocks are reachable from the keyboard (#2466).** Since #2164 every content code block takes keyboard focus and has a name, so a reader without a mouse can scroll a long line. A plugin block's `:web` HTML never went through that pass, so a plugin `<pre>` still failed axe's `scrollable-region-focusable`. KilnCMS now runs a pass over that HTML wherever a block is rendered: the live page, the previews, `columns` cells and the fired `:web` artifact. The pass adds `tabindex="0"`, `role="group"` and `aria-label` in the content's language to each `<pre>`, but only what the tag lacks. A `<pre>` that already has a `tabindex` is left exactly as written, and a plugin's own `role`, `aria-label` or `aria-labelledby` is kept. Comments and the content of `script`, `style`, `textarea` and `title` are not touched. Plugins need no change. The `:json` artifact is unchanged. Artifacts fired before the upgrade: see [plugin-code-blocks-refire](#plugin-code-blocks-refire).

<a id="unlock-link-lifts-before-it-is-spent"></a>

- **An unlock link no longer gets used up when the pause can't be lifted (#2511).** A redeem used to revoke the link first, then lift the pause and ignore whether the lift worked. So a fault in the counter store spent the link, left the account paused, and still showed "The sign-in pause on your account is lifted". Now the pause is lifted first. If the store can't take it, the link is not spent, the refusal is logged with reason `unavailable`, and the page answers `503` (`Retry-After: 60`): "We couldn't lift the pause just now. Your link still works: try again in a minute." Lifting is idempotent, so two concurrent redeems both lift and exactly one spends the link.

<a id="ci-missing-shard-gate-2525"></a>

- **CI fails by name when a test shard is never scheduled (#2525).** GitHub has dropped whole matrix jobs from a run (run 42673799478 never created `Test (shard 2)` or `Test (shard 4)`). A job that never existed is not failed, cancelled or skipped, so the matrix's combined result stayed `success`. The run went red only because the coverage merge counted four coverdata files instead of six.
  - Each shard now uploads a `shard-ok-N` marker when it succeeds. The required `Compile, lint, scan & test` gate runs `scripts/ci/check_shard_markers.sh`, which fails unless every shard from 1 to `SHARD_COUNT` left one. Its error names the missing shards and says to re-run the whole workflow (`gh run rerun <id>`), because "Re-run failed jobs" cannot recreate a job that never ran. The coverage merge's error gives the same advice.
  - Contributors only: no upgrade steps. Each run keeps a few bytes of `shard-ok-*` artifacts for 7 days.

<a id="backup-history-paths-hidden"></a>

- **The Backups page hides the server's paths while the console shares an origin (#3781).** With `KILN_CONSOLE_HOST` unset and more than one organization (or while Kiln can't tell yet), the Settings tab already hid `BACKUP_DIR`, but the Backups page still named it. It now hides the backup and media directories, the manifest's path, the full paths of the last run's files (their names stay), the off-site target, the rclone remote, and `backup.sh`'s error text: the last run's, and that of runs imported from cron. Each is replaced by a note. Kiln's own run errors name no paths and are still shown. Threat-model residual 16 is updated. See [Paths hidden while the console shares its address](../backups.md#paths-hidden-while-the-console-shares-its-address).

<a id="backup-before-migrate-off-note"></a>

- **"Back up before migrations" no longer reads as a promise while in-app backups are off (#3780).** On the Backups Settings tab the row keeps showing On from `BACKUP_BEFORE_MIGRATE`, and adds "Off while in-app backups are off" while `BACKUP_ENABLED=false`, because the boot skips that backup then. No upgrade action.

<a id="registration-standing-admin-decides"></a>

- **Registrations: only a standing admin decides, and the queue shows what approving grants (part of #2515).** An admin whose site admin tier comes from a temporary grant can still see the Registrations queue, but can no longer approve or reject, and no longer gets the registration notice or email. Before, only a temporary *platform* admin was refused. The page tells them why. Approve and reject now use `AdminOfMembershipOrg` with `standing?: true`. Separately:
  - A row that a platform admin gave audiences while it waited now says "Approving also grants: member", and the approval's confirmation names them (#3396).
  - Those audiences now keep an unconfirmed applicant's account from being erased on rejection, as audiences on the account already did (#3397).
  - Checkout on a site whose registration settings can't be read asks the member to try again, instead of blaming the payment provider.
  - The `/account` waiting notice no longer says "here" when read on another site's host.
  - Registrations and Your settings say who is told about new registrations.
  - An erasure refused at its last check gets its own message instead of "You don't have permission".
  - Upgrade note: anyone who relied on a temporary site admin grant to clear the queue needs a standing admin membership, or a standing platform admin. See [the upgrade note](#registration-standing-admin-upgrade).

<a id="plugin-metadata-reads-bounded"></a>

- **Plugin check metadata reads are bounded (#3812).** A plugin whose security check metadata blocks can no longer hang `mix kiln.plugins.doctor` or the System page. Each read is cut off after one second, and the doctor reports the plugin as a problem. This covers `mix kiln.plugins.doctor`, System's plugin list and `mix kiln.plugins.list`, for a plugin whose `security_checks/0`, or a check's `title/0`, blocks; it is logged once.

<a id="backup-preflight-json-core-limit"></a>

- **`bin/backup preflight --json` reports a refused core limit as JSON (#3561).** Scripts reading `bin/backup preflight --json` used to get nothing on stdout when the host refused to turn off core files: the refusal went to stderr as text. It's now the command line's usual JSON object, with `ok: false`, `exit_code: 1` and `error.code` `core_limit`, and the exit status is still 1. A `not_found` for a run id now says "no backup with id … is recorded" instead of speaking of files under its stamp. CI now runs the real core-file test on Linux, and docs/backup-cli.md lists the database setups preflight hasn't been tested with.

<a id="killed-operation-job-reopens-form"></a>

- **A killed operation job no longer leaves its form closed for good (#3840).** A follow-up to [Empty trash and deleting a form with submissions back up first](#backup-before-editor-operations).
  - Every operation job stamps its Oban meta `settled` when it ends, and `started` before it deletes.
  - Every 5 minutes the hold sweep looks for jobs that are over (discarded, cancelled, or executing past 150 min + 2) without `settled`. If such a job never started deleting, it reopens the form as the admin who asked, unless any of these holds:
    - another delete of it is queued;
    - the form changed after the request;
    - the admin no longer may.
  - A `:running` hold whose job died becomes `operation_failed` with `swept:killed` at once (label "held (its job was stopped)"), instead of after 24 hours.
  - Jobs queued before this release are never swept (`args.marks`).
  - `KILN_BACKUP_HOLD_SWEEP_CRON=false` now also turns off the automatic reopen. A deploy-killed job's form reopens only after about 150 to 157 minutes.
  - No migration; a rolled-back release reads `swept:killed` as a releasable `operation_failed`.

<a id="form-default-value-must-match"></a>

- **A default that pre-selects nothing is refused (#2718).** The public form pre-selects a choice only when the default value matches an option exactly, and a rating only on a whole star count. Until now any other default was saved without a word and then did nothing. The field settings now refuse such a default ("must match one of the options exactly", "must be a whole number from 1 to N"). They also refuse removing or respelling the option a default names, lowering Stars below it, or retyping a field so its default no longer fits: clear or change the default first. Kiln never clears it for you.
  - A default an older release saved is kept and still lets the field's other settings and its order save. Field settings flags it ("Default matches no option: …"), and copying the field or duplicating its form makes the copy without it, with a message saying so.
  - No migration. Existing bad defaults keep working as before (they pre-select nothing) until someone edits the default, the options, the type or the stars. Code that writes form fields gets a new `Ash.Error.Invalid` on `default_value` for such writes ([upgrade note](#form-field-default-value-422)). See [Pre-select an option with a default value](../forms.md#pre-select-an-option-with-a-default-value).

<a id="reference-dropdown-refresh"></a>

- **The reference dropdown re-reads its list when opened (#2675).** A reference field shown as a dropdown used to read its list of records once, when the editor opened. A record made in another tab (or deleted) stayed missing (or listed) until the page was reloaded. The list is now read again each time the dropdown takes focus, at most once every five seconds, with the same permissions and site as before. If the list has grown past 100 records, the dropdown turns into the search box, as it would on load. A record you had already picked stays picked even if it no longer appears in the list. Titles in the dropdown and in a search over several types now sort with case ignored, so "apple" no longer sorts after "Zebra".
  - Safari on macOS can keep showing the options it opened with until the list is reopened; Chromium and Firefox update an open list in place.

<a id="cron-off-spellings-any-case"></a>

- **Cron off-spellings in any case (#2790).** Every `KILN_*_CRON` variable could already be switched off with `false`, `off`, `no` or `0`, but only in lower case. `KILN_LINK_CHECK_CRON=FALSE` or `=Off` warned on stderr ("not a valid cron expression") and only dropped the schedule as a side effect of being invalid. That was inconsistent with every boolean variable, which reads `TRUE`/`Off` in any case. Cron values now use the same off-spellings (`KilnCMS.Config.Env`), trimmed and matched in any case, with no warning. Cron expressions and `@`-macros are used exactly as written. `true`, `on`, `yes` and `1` are still not a schedule: they warn and leave the job unscheduled, as before. No upgrade action is needed: a deployment that wrote `FALSE` got the same result before (the job off), just with a warning. See [Cron variables](../environment-variables.md#cron-variables).

<a id="form-retention-skips-raising-form"></a>

- **One form's failing retention prune no longer stops the whole run (part of #3843).** The daily form retention job skipped a form whose prune returned an error, but a prune that raised (a database error, a cutoff out of range) ended the job, and every form and site after it went unpruned that run. Such a form is now handled like one that returned an error: it is logged ("form retention: form_id=… org_id=… not pruned: …"), counted as failed, and skipped, and the job returns an error so Oban retries it. Batches the prune committed before the raise stay deleted.

<a id="section-layouts-newer-release"></a>

- **A section layout from a newer release no longer breaks its type after a rollback (#3293).** A section layout whose `display` or `initially` only a newer release knows used to fail every read of its type's layouts once you rolled back. The content editor, the fields admin, the schema export and field sync errored; a field Save or delete in that section was refused ("Couldn't save the section layout." or "Couldn't delete that field: its section's layout could not be removed with it."); the boot sweep failed that type on every run. Only SQL removed the row.
  - **Such a layout now loads and renders as the default**: an accordion that opens by itself (`display` and `initially` are `KilnCMS.Types.KnownAtom`; input is as strict as before).
  - **Sections panel.** "Shown as" reads **From a newer release**. Choosing a layout replaces it, and changing only **Starts** keeps the display the section renders as. A help tip next to each **Sections of** heading links [If a section layout does not save](../extending-content.md#if-a-section-layout-does-not-save).
  - **Renaming or moving the section's last field** saves. The layout moves as what this release shows (the default), so the newer release's layout for that section is lost. **Deleting the field** deletes the layout with it.
  - **Saving another section's layout, a field sync import with prune, and the boot sweep keep it**, even when no field is in its section. The sweep counts it as "kept (unknown layout)", logs a warning with its stored values, and no longer fails. The **field sync export** leaves it out, since importing the value here would be refused, and the **schema export** does not report its display.
  - **To delete those that no field is in**, run on the serving node, first as a dry run:

    ```bash
    bin/kiln_cms rpc 'KilnCMS.Release.prune_section_layouts(delete_unloadable: true, dry_run: true)'
    bin/kiln_cms rpc 'KilnCMS.Release.prune_section_layouts(delete_unloadable: true)'
    ```

    Each line prints the stored `display` and `initially`: note them to set the layout again after rolling forward. Without `delete_unloadable: true` each such layout prints as `Kept …`. A layout whose section still has a field is never deleted: lay it out again in the panel. The summary now reads `N pruned, N skipped (unknown type), N kept (unknown layout), N failed`.
  - No migration, no setting. A row you already deleted by hand needs nothing more. See [Layouts a newer release wrote](../extending-content.md#layouts-a-newer-release-wrote).

<a id="sub-field-default-and-deleted-tier"></a>

- **A sub-field edit keeps its API-set default; billing notices a deleted tier (#3409).**
  - **Fields.** The field form has no default input for some types (media, reference, flexible and others), so a default for one of them can only be set through the API. Editing a top-level field already kept it; editing a sub-field of a group or item type dropped it. A sub-field edit now normalizes against the stored sub-field: the default stays while the type stays the same and is dropped when the type changes, and stored validation constraints the form has no input for survive too.
  - **Billing.** Edit and delete on the Billing page read the tier again instead of trusting the list loaded with the page. A tier another admin deleted meanwhile gets "That tier no longer exists.", the list reloads, and an open edit of that tier closes; a save of it that fails does the same. Edit opens the tier as it is stored now.
  - No migration.

<a id="ashadmin-media-purge-removed"></a>

- **AshAdmin no longer offers a media purge that left the files behind (part of #3295).** The developer admin (AshAdmin, mounted at `/admin` only when `dev_routes` is on, so never in a production build) listed the media item's `:purge` among its destroy actions. That action deletes only the database row; removing the stored original, its variants, cached transforms and any private-storage original is the job of the media library's trash (**Media**, then **Trash**, **Delete permanently**), which does it after the purge. A purge from AshAdmin therefore left every file of the item in storage with nothing recording where it was.
  - AshAdmin now offers only `:destroy` for media: the soft delete that moves the item to the trash and keeps its files, so it can still be restored. Delete media permanently from the media library's trash; see [Delete permanently](../trash.md#delete-permanently).
  - Files already orphaned by an AshAdmin purge are not found or removed by this change. Content documents keep their AshAdmin purge: they have no stored files.
  - This is the first of the items tracked in #3295; the others are still open.

<a id="trashed-ancestor-takes-children"></a>

- **A page under a trashed parent can take children (#3378).** Trash is a soft delete: a trashed document's children stay where they are and come back under it on restore. Until now, a page with a trashed ancestor was stuck: indenting or moving a page under it was refused with "is not a page in this site", it was missing from the content editor's **Parent** picker, and its breadcrumb stopped short without saying so.
  - The move is accepted, and trashed ancestors and trashed descendants count toward the five-level limit, so a restore never nests anything too deep.
  - The **Parent** picker lists these pages in a group titled **Parent in the trash**, at their real depth. The breadcrumb, and the picker when the direct parent is in the trash, show **Parent unavailable** where an ancestor is in the trash or not readable to you.
  - The structure page's **Indent** button is judged on the real depth of the row above, and is off under a row whose parent you can't read.
  - A document's `[ancestors]` slug path keeps the trashed parent's segment, as its children's paths already did, so URLs don't change while a parent is in the trash.
  - A page still can't be placed directly under a trashed one, and a live parent the editor can't read is still refused. To decide placements, the checks read trashed rows' `id` and `parent_id` without authorization, scoped to the site (and, for entries, the type); see [policy-matrix.md](../policy-matrix.md) and [Children of a trashed document](../trash.md#children-of-a-trashed-document).
  - No migration.

<a id="legacy-tier-add-kept"></a>

- **Add or invite never lowers a legacy editor or admin (#3178, #3179).** An account from before per-site memberships, with no membership at all, still holds its legacy role on the default site. Adding its confirmed address from **Team** (or, as a platform admin, from **Registrations**) at a lower tier used to write exactly the tier picked, so picking *Viewer* made a legacy editor a viewer. An accepted invitation never did that.
  - **Now the direct add follows the invitation's rule.** The legacy tier is written to a default-site membership of its own and kept. Team says "They were already an editor here, above the tier you picked; nothing was lowered. Use Edit to change it." (or "an admin"; Registrations says "Use Edit on Team"), and the notice mail names the kept tier. A pick at or above the legacy tier is an ordinary add.
  - **A custom role picked with the lower tier is not applied**, because it went with that tier ([#3180](https://github.com/The-Verscienta/kiln_cms/issues/3180)). To lower the account on purpose, click **Edit** on its row on Team.
  - **Code** calling `Accounts.add_or_invite_member/2` can get a new outcome, `:kept_legacy_tier`, with `membership:` the carried row. See [Invite someone to a site](../account-administration.md#invite-someone-to-a-site).
  - **#3179 is ruled out, and now covered by tests.** Only a brand-new account is ever queued for approval, as a viewer, so approving a registration never lowers anyone. An existing legacy account that signs in through the default site's own single sign-on is let in at its standing tier with nothing queued, even when that sign-on's new accounts wait for approval, and another site's single sign-on refuses it.
  - No migration, no setting.

<a id="editor-idle-tab-overwrite"></a>

- **An idle editor tab can no longer undo a co-editor's save (#3284).** Since #2775 an idle editor redraws itself when a co-editor saves. Two things in the browser could still put the old text back without a warning:
  - **The field your cursor was in.** The browser does not redraw a focused input, and it stays focused when you switch to another window or tab. Now, if the co-editor changed the field you were last in (the title, the slug, an SEO field or a block's text), you get the *Someone else saved changes* banner instead of a redraw. A cursor resting in a field they did not change gets no banner. A cursor that moved on to a button still counts as being in the field, so a later change there raises the banner, and autosave waits until you click **Reload**; nothing is lost.
  - **An edit still on its way to the server**: rich text in its short typing delay, a field change, or a Save clicked at that moment. Each now carries the editor generation it was typed under, and one from before the redraw is not applied. You see "This content was reloaded while your last edit was on its way, so that edit was not applied. Check the field or text block you were editing." once.
  - With the collaborative-editing prototype on, rich-text editors are not redrawn, and a stale field change is not caught there.
  - A page still running the old JavaScript sends no generation and behaves as before until it is reloaded. No migration. See [When a co-editor saves while you have the document open](../working-copy.md#when-a-co-editor-saves-while-you-have-the-document-open).

<a id="billing-webhook-event-retention"></a>

- **Billing webhook events are deleted after retention (#3303).** Each recorded provider webhook event keeps the provider's payload, with the customer's email, name and amounts, and nothing ever deleted one.
  - A daily job (`KilnCMS.Billing.WebhookEventPurgeWorker`, `KILN_BILLING_WEBHOOK_PURGE_CRON`, `50 3 * * *` by default, `false` turns it off) now deletes `processed` and `ignored` events received more than `KILN_BILLING_WEBHOOK_EVENT_RETENTION_DAYS` days ago: 30 by default, 7 to 36500. The floor of 7 keeps each event's record past Stripe's 3-day redelivery window, so a redelivery is still recognised and acknowledged.
  - Events still `received`, `processing` or `failed`, and those the sweeper gave up on, are kept whatever their age, for an operator to look at.
  - It runs whether or not billing is configured, since rows recorded before the credentials were cleared still hold customer data.
  - The purge runs as the billing system actor through a new `:purge` action, which deletes settled rows only, in pages of 500. It fails closed: a lost grant fails the job rather than reporting that nothing was purged. A run that deletes anything logs `billing: purged N webhook events past retention`.
  - See the [upgrade note](#billing-maintenance-upgrade) and [Retention of recorded events](../memberships.md#retention-of-recorded-events).

<a id="billing-membership-reconcile"></a>

- **Stale paid memberships are reconciled with the provider (#3304).** When a membership's provider events were lost (the endpoint was disabled, the sweeper gave up, or they were past the provider's retry window), the row kept its last state, for example `active` long after its period ended.
  - **Which rows.** An hourly sweep (`KilnCMS.Billing.ReconcileWorker`, `KILN_BILLING_RECONCILE_CRON`, `25 * * * *` by default) takes each `active` or `past_due` membership with a provider subscription whose period ended more than a day ago, skipping rows a provider event or an earlier reconcile stamped within the last hour. At most 100 per site per run, oldest period end first; a run stops calling the provider after 20 minutes. It does nothing until billing is configured.
  - **What it applies.** It retrieves the subscription and applies its status, period end and cancel-at-period-end through the same checks, entitlement recompute and trail row as a webhook event. When the provider reports exactly what the row holds, nothing is written. A response without a period end keeps the stored one.
  - **How it is ordered.** The provider's state is applied as an ordered event stamped with the retrieval time: Kiln's own clock, to the second, read just before the call, which also becomes the row's `last_provider_event_at`. Events created before the retrieval and delivered late are then ignored, since the retrieved state already includes them. An event the webhook worker applies while the call is in flight is not overwritten: a cancellation that lands then stays a cancellation. Because the stamp is Kiln's clock and events carry the provider's, keep the server's clock synchronized.
  - **When the provider can't help.** A subscription the provider does not know (404) is logged at warning and left alone; a provider error is retried next run.
  - Trail rows it writes have no provider event id and carry `metadata` `{"source": "reconcile"}`. Each run logs one summary line and emits `[:kiln_cms, :billing, :reconcile]` with `checked`, `changed`, `unchanged`, `ignored` and `failed` counts.
  - See the [upgrade note](#billing-maintenance-upgrade) and [Reconciling memberships with the provider](../memberships.md#reconciling-memberships-with-the-provider).

<a id="field-sync-in-transaction"></a>

- **A save during a field rename no longer drops the field's value (#3372).** Renaming, deleting or reshaping (flipping `multiple`) a custom field rewrites the values stored under it, on live records and their pending drafts. The field change used to commit first and the values were rewritten afterwards. An editor's save in between was checked against the new field list while the record still held the old key, so the value was dropped from that record.
  - The rewrite now runs in the field change's own transaction. A save made meanwhile is checked against the old field list and keeps the value for the rewrite to move, or waits for the rewrite and is told the record changed elsewhere.
  - A rewrite that fails now refuses the field change, with nothing changed (the [upgrade note](#field-sync-refused-upgrade) has what that means for admins and for code).
  - One narrow case remains: a save built from the field list before the rename that stores the field's first value on a record that had none still commits it under the old key, and the next write drops it with a warning.
  - No migration. See [Working copies](../working-copy.md) and [field-sync.md](../field-sync.md).

<a id="federation-republish-object-id"></a>

- **A document published, unpublished and published again now reaches its Mastodon followers (#3712).** When Mastodon gets a `Delete`, it records a tombstone for the object id (`<origin>/ap/object/<document id>`) and refuses any later `Create` of it, whatever the activity id. #3677 made activity ids unique per publish, but the object id stayed the same.
  - The first `Create` after an unpublish now names `<origin>/ap/object/<document id>/<suffix>`. The suffix is that publish's `published_at` in unix microseconds, stored when the `Create` goes out, so backdating the record later does not move it. Each later re-publish gets a larger suffix.
  - A document that was never unpublished keeps its bare object id, so posts that already federated keep getting their `Update`s.
  - The current id is recorded in a new table, `federation_objects`: one row per withdrawn document per site, written only by the announce worker as the federation system actor, and never pruned.
  - Recording the tombstone, choosing the id and queueing the fan-out happen in one transaction, one document at a time. A `Delete` that runs after the document was published again is dropped instead of withdrawing the re-publish.
  - An edit whose re-publish `Create` hasn't gone out yet is sent as that `Create`.
  - `GET /ap/object/:id/:suffix` serves the suffixed object, and the outbox lists each `Create` under the id it was delivered with. Only the current id resolves; any other answers 404.
  - Documents whose `Delete` went out before this release have no record of it, so their next publish still uses the bare id ([upgrade note](#federation-objects-upgrade)). See [What federates](../federation.md#what-federates).

<a id="field-delete-retype-refires"></a>

- **Deleting or retyping a custom field re-fires its type (#3416).** `BustTypeRegistry` now re-fires every published document of the owning type whenever a field definition is destroyed, at any depth (top-level field, group or item-type sub-field, link field, item type), and whenever its `field_type` changes. Before, a delete re-fired only when the field carried a delivery flag, so `/api/content`, `/api/sync` and the other fired artifacts kept serving a deleted unflagged field's value — `SyncFieldValues` purges the stored key in SQL but never touches artifacts.
  - **Retype.** The re-fire rebuilds everything the fire derives from the type (a computed value, reference and media snapshots, location, plain/portable/LLM text, search text). It does not convert the stored value: a string field retyped to integer still serves the old text until the document is edited.
  - **Cost.** Deleting a field on a type with many published documents now queues one fire per document, as renaming one already did.
  - No migration; rolling back is safe.

<a id="custom-field-errors-translated"></a>

- **Custom-field coercion errors are translated (#3324).** Every message `ApplyCustomFields` and `FieldValue` build ("must be a whole number", "must be an existing media item", "is not a sub-field of this group…", reference-list item errors, …) goes through the `errors` gettext domain, and a list item's type error names the item with the same `"%{field} item %{position}"` a value rule has used since #2683 (`FieldConstraints.item_label/2`). In fr/es one list no longer reports "item 2" next to "élément 2".
  - The JSON:API `code`/`source.pointer` and GraphQL `code`/`fields` are unchanged; only `detail`/`message` text follows the locale. English wording is unchanged.
  - Messages from plugin field types' `cast/2` are still the plugin's own text.

<a id="visual-editing-item-lists"></a>

- **Item lists are click-to-edit in visual editing (#3384).** The annotated preview (`GET /api/visual-editing/:type/:slug`) used to stega-encode a block's plain-text fields but never the prose inside its item lists. FAQ questions and answers, how-to step names and text, gallery `alt` and `caption`, and accordion panel titles and content could not be clicked. They are encoded now. So is every key a plugin block declares with `translatable: [...]` on an `{:array, :map}` field. Clicking one opens the in-context editor on its block, as for any block field.
  - **Payload.** Each payload gains two keys, which are additive: `item`, the item's zero-based position in the delivered array, and `key`, the item key holding the value. Here `field` is the list field (`items`, `steps`, `images`, `panels`). A client that reads only `field` and `block` keeps working. Explicit annotations take `data-kiln-item`, `data-kiln-key` and now `data-kiln-locale`.
  - **Front ends.** These strings now carry an invisible stega tail in preview mode, as heading text already does. Run one through `KilnBridge.clean()` before you use it as a React key, an anchor id, or a length, or compare it with another value. URLs and media ids in the same items are untouched.
  - **Plugin authors.** A key named in `translatable: [...]` is now also encoded for visual editing. Leave out a key that holds an identifier the value check cannot recognize, such as a person's name used as a lookup.

<a id="in-context-editor-single-locale-slug"></a>

- **A locale-less link to a single-language slug opens it (#3370).** The in-context editor (`/editor/site/:type/:slug`) opened a link with no `?locale=` only when the slug's one variant was in the default locale. For a slug that exists only in, say, `fr`, it answered "No such content to edit". It now opens the one variant you can read, whatever its locale, and the edit bar shows that locale's code.
  - A slug with variants you can read in more than one locale is still refused rather than guessed. "One" counts the variants you can read.

<a id="calendar-follows-releases-and-trash"></a>

- **An open calendar keeps up with releases and the trash (#3442).** The Calendar re-queries when something it plots changes, but only content writes told it so. A release's go-live chip stayed on an open grid after the release was rescheduled, started or canceled elsewhere, and a trashed page's chip stayed until some unrelated write or a reload. Dragging such a chip was refused, so nothing wrong was written; the grid was just out of date.
  - Every release action that changes a release's state, go-live time, publish time or name now broadcasts to the org's open calendars after it commits, and so do trashing and restoring content.
  - Nothing to do on upgrade.

## Security

<a id="newsletter-confirmation-cooldown"></a>

- **Newsletter confirmation mail has a per-address cooldown (#2500).** Signing up again with an address that is still waiting for confirmation re-sends the confirmation link, because people lose the first one. Until now the only bound on that was the per-IP `:form` bucket, so someone rotating IP addresses could make a site mail an inbox that never asked for it, and harm the site's sender reputation. Each address now has at most one confirmation mail per ten minutes and three per day, per site.
  - The sign-up itself is never refused. Inside the cooldown it succeeds with the same "check your inbox" page, so the page still doesn't reveal which addresses are pending. Only the mail is withheld.
  - `name+tag@example.com` and `name@example.com.` share `name@example.com`'s budget. Provider-specific aliases (Gmail's ignored dots) are not folded.
  - An administrator adding a subscriber at **Editor → Newsletter** is not subject to the cooldown. That is the way to get someone a fresh link inside it.
  - The windows are fixed and aligned to the clock, so two mails can go out seconds apart across a boundary.
  - Withheld mails are logged without the address ("Withheld a newsletter confirmation mail"): at `info` inside the ten minutes, and at `warning` once the day's three are spent.
  - The limits are not configurable. No migration; the budgets live in the existing throttle store. See [Newsletter](../newsletter.md#repeat-sign-ups-and-the-confirmation-mail).
