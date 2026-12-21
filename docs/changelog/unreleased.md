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

- **Turn backup encryption on only after every node runs this release: a node on an older release ignores the setting for the backups it starts or resumes itself (part of #3824).** A 1.17.x node reads the encryption variables but never applies them.
  - **Mixed cluster.** Each backup records, when it starts, the keys it is encrypted to, and every later step seals to them on whichever node runs it. Those later steps are queued under step names older releases don't know (`sealed:dump`, `sealed:archive`, …), so an older node that fetches one waits (30 s at a time, up to 20 times), then gives it back and in the end cancels it, writing nothing; a node on this release runs it in the meantime. An encrypted backup is never finished in plaintext. A backup an older node starts itself is plaintext, though: upgrade every node, then set the variables and restart.
  - **Rollback.** Rolled back to 1.17.x with the variables still set, new backups are plaintext again, and nothing says so: the Settings tab shows the old "Not applied to backups yet" note. A backup this release started encrypted and left running ends canceled on 1.17.x, with nothing written in plaintext. Don't **resume** such a backup from a 1.17.x node: its own resume rebuilds the dump and media in plaintext beside the `.age` files. Start a fresh backup instead, or resume it after upgrading again. If a node on this release later meets a step an older release queued for that backup, it fails the backup rather than mixing the two. Encrypted backups already written stay encrypted, and 1.17.x can still check and restore them; 1.16.x only recognises them ([Restoring an encrypted backup](../backups.md#restoring-an-encrypted-backup)).
  - No migration. A host that runs `scripts/backup.sh` from cron is on whatever copy of the script it has: update it with the release, or its backups stay plaintext.

<a id="api-key-last-used-upgrade"></a>

- **One migration adds the nullable `api_keys.last_used_at` column (#2523).** It only adds a column, so a node on the previous release ignores it.
  - Existing keys start with no recorded use, so until each key's next request the security posture's **API keys** check counts it from its creation date. Right after the upgrade, every key created more than 90 days ago shows as unused and the check reads **Review**; each key clears on its next request.
  - No new setting, nothing breaking. See the [API key entry](#api-key-last-used).

<a id="admin-allowlist-confirm-upgrade"></a>

- **A narrowing admin allowlist save now waits for a confirmation (#2494).** An admin who saves a list that leaves out a network the current list allows (or turns the list on, or turns on **Also restrict sign-in**) must click **Confirm new list** from an address on the new list within 10 minutes, or the change lapses.
  - **Scripts.** Code that saves the list through `KilnCMS.CMS.save_site_admin_allowlist` now gets a held save for a narrowing list. Follow it with `KilnCMS.CMS.confirm_site_admin_allowlist`, which needs the `pending_at` the save returned and a `client_ip` the new list admits ([Save the list from a script](../admin-allowlist.md#save-the-list-from-a-script)), or use the operator release task (`KilnCMS.Release.admin_allowlist/1`), which acts on the active list and clears a pending one.
  - **Migration.** One expand-only migration adds three nullable columns to `site_admin_allowlist`: `pending_cidrs`, `pending_restrict_sign_in` and `pending_at`. No new setting.
  - **Rollback** is safe: an older release ignores a pending list and keeps enforcing the active one. See the [Added entry](#admin-allowlist-confirm).

<a id="api-key-networks-upgrade"></a>

- **API keys bound to networks need the real client address (#2494).** Binding a key is opt-in, so nothing changes until a key is created with networks. One expand-only migration adds `api_keys.allowed_cidrs` (text array, not null, default empty).
  - **Behind a proxy,** a key's networks are checked against the address the server resolves for the request. Set `TRUSTED_PROXIES` or `CLIENT_IP_HEADER` before binding a key, or every bound key is refused, because each request appears to come from the proxy ([deploy-platforms.md](../deploy-platforms.md#client-addresses-and-rate-limiting)).
  - **Fly.io and DigitalOcean App Platform:** without `CLIENT_IP_HEADER` set and honoured, the `/ws/bridge` socket can't see the client address, and a bound key is refused there. HTTP surfaces work when `TRUSTED_PROXIES` or `CLIENT_IP_HEADER` resolves the client.
  - **Rollback fails open:** a release older than this one ignores the networks, so a bound key works from anywhere again. Revoke such keys before rolling back if the binding matters. See the [Added entry](#api-key-networks).

<a id="sub-field-editor-inputs-upgrade"></a>

- **A field sync file with a sub-field `widget` can't be imported by an older build (#2673).** 1.17.x and older offer a group or flexible item sub-field no editor input, so they refuse such a file with *this field has no choice of editor input* on the sub-field's path, and write nothing. A site that never picks one exports `"widget": null` on every sub-field, which every release reads.
  - To move a file to an older build, set the sub-fields' `"widget"` to `null` first: *Editor inputs (`widget`)* in [field-sync.md](../field-sync.md) has a `jq` recipe. See also [Moving a file to an older build](../field-sync.md#moving-a-file-to-an-older-build).
  - An older release reading a stored sub-field widget draws the default input and clears the widget the next time the sub-field is saved in its admin. No migration. See the [Added entry](#sub-field-editor-inputs).

<a id="security-log-metadata-upgrade"></a>

- **Both security log CSV downloads gain an eighth column, `metadata` (#2843).** It is the last column, so a script that reads the CSV by position keeps working; one that expects exactly seven columns must allow the eighth. No migration, no setting. See the [Changed entry](#security-log-metadata).

<a id="registration-expiry-upgrade"></a>

- **Two migrations add nullable columns, `site_registration.expire_unconfirmed_after_days` and `org_memberships.expired_at`, and a new daily job, `KILN_REGISTRATION_EXPIRY_CRON` (`20 4 * * *`), is scheduled by default (#2515).** Nothing changes for any site until a standing admin sets the number of days on **Registrations**; the job does nothing on a site without it.
  - `org_memberships.expired_at` marks a registration the expiry rejected, so it can [go back in the queue](#registration-requeue) once the applicant confirms. Existing rows get `NULL`: every rejection made before the upgrade reads as an admin's, and nothing re-queues it.
  - `KILN_REGISTRATION_EXPIRY_CRON=false` (or any off-spelling) leaves the job unscheduled. The setting is then kept but nothing is turned away, and the Registrations page says "The expiry job is turned off on this server" beside it.
  - The migrations only add columns. A node on the previous release neither shows the setting nor runs the job, and saving the Registrations settings there leaves a stored value as it was. Rolling the pin back stops the expiry; rows it already rejected stay rejected, and the previous release neither re-queues them nor offers the applicant the button. A confirmation handled by a node on the previous release during a rolling deploy does not re-queue either; the applicant can still ask from `/account` once the new release serves them.
  - See the [feature entry](#registration-expiry) and [`KILN_REGISTRATION_EXPIRY_CRON`](../environment-variables.md).

<a id="artifact-updated-at-upgrade"></a>

- **Fired `json` artifacts move to `format_version` 5 (a new `updated_at` key), so each published document is re-fired after the deploy, when it is first read. On a large site, run `mix kiln.refire_all` off-peak instead of waiting for reads (#3970, part of #3951).** No migration, no new setting.
  - **How documents converge.** The first read of an older artifact still serves the old body and queues a re-fire behind it. A document nobody reads keeps its old artifact. `mix kiln.refire_all` (on a release, `/app/bin/kiln_cms rpc "KilnCMS.Firing.Sweep.run()"`) re-fires every published document up front. Wait until every node runs this release: a node on the old one writes version 4 again ([Re-render published content after an upgrade](../releasing.md#re-render-published-content-after-an-upgrade)).
  - **The firing queue.** These re-fires share the `firing` queue with editors' publishes, at the same priority. On a large site a backlog, from reads or from the sweep, can delay when a new publish reaches the artifact. Run the sweep off-peak, and watch it drain with `KilnCMS.Firing.Sweep.pending()`.
  - **Before a static export,** run the sweep and wait for it to finish. An export copies the stored artifacts, so one made earlier writes the old bodies ([static-export.md](../static-export.md)).
  - **What consumers see.** The `json` `ETag` of each re-fired document changes once, so a client that revalidates downloads the body again; a `?fields=` read that doesn't name `updated_at` is unaffected. `/api/sync` sends every re-fired document again, so expect large deltas after a sweep. No webhook is sent unless you sweep with `--notify`. A cache that answers `If-Modified-Since` itself can keep the old body, because a re-fire does not move `Last-Modified`.
  - **Generated types and strict validators.** The exported schema closes each content type to unknown keys, so a client that validates artifacts against a saved copy of `GET /api/schema` refuses the new key until it fetches the schema again. A CI job that runs `mix kiln.export.schema --check` or `kiln-types --check` fails until the file is regenerated. Generated Swift and Kotlin models ignore unknown keys and keep decoding.
  - **Rollback** is safe. An older release serves version 5 artifacts as stored, with the extra key, and logs a warning at most once a minute; `mix kiln.refire_all` on that release rewrites them. See the [Added entry](#artifact-updated-at).

<a id="readback-checks-upgrade"></a>

- **A deployment that sets its own Oban `queues:` list must add `readback: 3`, or no read-back check or sweep runs (part of #3951).** A deployment that keeps the list in `config/config.exs` has the queue already.
  - **Add it even if you approve no page address.** The sweep is scheduled on every install, so without the queue one job that never runs builds up in `oban_jobs` every ten minutes. With an address approved, checks are opened and acknowledged, and nobody ever looks at a page. See *Your own Oban `queues:` list* in [deploy.md](../deploy.md).
  - **Pool size.** The default queue limits now add up to 60, where [performance.md](../performance.md) used to say 53: 3 of that is the new queue, and the rest is queues earlier releases added. The new queue is idle, apart from the sweep, until an address is approved.
  - **Migration.** One migration creates `readback_targets` and `readback_checks`, and changes no existing table.
  - **New setting.** [`KILN_READBACK_SWEEP_CRON`](../environment-variables.md#read-back-checks-3951) says when the sweep runs (`*/10 * * * *`). It picks up checks whose webhook or job was lost and makes no outbound request. `false` turns it off: checks still run, but one that loses its place stays open.
  - **Rolling deploy.** A node on the previous release knows nothing of checks. If it delivers the webhook of a check, the sweep on an upgraded node picks the check up.
  - **Rollback** is safe. An older release ignores both tables and doesn't poll the queue, so checks stop where they are. After upgrading again, a check acknowledged more than a day earlier is settled without another look.
  - See the [Added entry](#readback-checks).

<a id="first-value-field-change-upgrade"></a>

- **During a rolling deploy, leave custom fields alone until every node runs this release: don't rename, delete or import them (#3875, #3876).** The protection in [A first value saved during a field change](#first-value-field-change) is a lock that nodes on an older release neither take nor wait for. While both run, a first value saved on one node during a field change on another can still be lost, as before.
  - **Code that writes content or fields** can meet an error where it used to succeed. An update that gives a custom field its first value while that field is being changed returns `Ash.Error.Changes.StaleRecord`, and a create returns an error on `custom_fields`. A field import and `mix kiln.join.retire` can now answer *try again in a moment*. In each case nothing was written, and running it again is the answer.
  - No migration and no setting. Rolling back is safe and brings the old behaviour back.

<a id="custom-fields-read-below-editor-upgrade"></a>

- **API clients below editor get less from `custom_fields`, and can't filter or sort by the whole map.** "Below editor" is an anonymous caller, a viewer and a `draft_write` key.
  - **Only declared, public fields are served,** on JSON:API, GraphQL (subscriptions included) and `/mcp`. A stored key that no field of the type defines used to be served and is now left out: define the field if clients need it.
  - **Replace `filter[custom_fields]` and `sort=custom_fields`** with `custom_filter[<name>]` and `custom_sort=<name>`. The whole-map forms are a `400`, *cannot be filtered or sorted as a whole*, also through a category, tag, tag group or media item, and also for an editor whose role hides a field from them. See *Custom fields* in [json-api.md](../json-api.md).
  - **`?as_of=` reads can be missing keys they had before.** The value of a field that is private today, or deleted since, is left out, and so is one whose name has belonged to more than one field. Don't read a missing key as "empty then" ([Custom fields in a historical read](../point-in-time.md#custom-fields-in-a-historical-read)).
  - **`claim.ai_disclosure` can be absent from a provenance manifest,** when the document's value is in a private field. Treat it as "not stated", never as `human`. A stored manifest changes when the document is next fired; `mix kiln.refire_all` does them all ([AI-generation disclosure](../provenance.md#ai-generation-disclosure)).
  - No migration, no new setting. Rolling back brings the old answers back.

<a id="custom-fields-write-limits-upgrade"></a>

- **Clients that write with limited rights must leave out fields they can't see, and send items with their `_id`.** This affects `draft_write` keys, and keys and accounts of an editor with `field_grants` or `field_read_grants`.
  - **A hidden field is refused whenever it is sent,** even with the value it already has: *custom_fields.<name> cannot be changed: outside your field grant for this content type*. Leave the key out; the stored value stays. A `draft_write` key gets *"<name>" is not a defined custom field* for a private field.
  - **Send every item's `_id`** in a flexible field, and a new UUID for an item you add. A `draft_write` key that leaves them out can get *has items that can't be matched to the stored ones — send each item with its _id*, when an item refers to a document the key can't read.
  - **Changing an entry's type needs `type_definition_id` in the `field_grants` of both types,** for an editor who has a list for either. The team page doesn't offer that key, so add it from code for an editor whose client moves entries. The other fields sent with the move must be in both lists too.
  - **The move no longer carries every value.** Only a field that is public in the old type, or private in both, keeps its value ([Change the type of an entry](../extending-content.md#change-the-type-of-an-entry)).
  - **Grants on an archived type now apply.** An editor whose list names a type that has since been archived was unlimited on its entries, and no longer is. Check those lists on `/editor/team`.
  - **A restore can list more under *These custom fields will be discarded*:** values saved under another type, or under a name that has since passed to another field ([Comparing and restoring versions](../working-copy.md#comparing-and-restoring-versions)).
  - No migration. Rolling back lifts the limits.

<a id="moved-entries-check-upgrade"></a>

- **Check entries that were moved to another content type: a value that was private in the old type may sit in a public field of the new one.** Up to 1.17.x a change of type kept every custom field value whose name both types define, so a value from a private field was published under a public field of the same name. This release drops it when an entry moves, but doesn't touch entries moved earlier. Nothing in the content editor changes an entry's type, so a site where no script, API client or MCP agent has done it has nothing to check.
  - **Run this query** once every node runs this release, against the Kiln database (with `psql`, for example). It only reads.

    ```sql
    WITH had_type AS (
      SELECT DISTINCT v.org_id,
             v.version_source_id AS entry_id,
             (v.changes ->> 'type_definition_id')::uuid AS type_id
      FROM entries_versions v
      WHERE v.changes ->> 'type_definition_id' IS NOT NULL
    ),
    field AS (
      SELECT type_definition_id AS type_id, name, private,
             name || COALESCE(former_names, '{}') AS names
      FROM field_definitions
      WHERE type_definition_id IS NOT NULL
        AND link_of_id IS NULL AND group_of_id IS NULL AND flex_of_id IS NULL
    )
    SELECT e.org_id,
           e.id AS entry_id,
           e.title,
           e.state,
           e.archived_at IS NOT NULL AS in_trash,
           now_type.name AS current_type,
           now_field.name AS field,
           string_agg(DISTINCT old_type.name, ', ') AS private_in,
           COALESCE(e.custom_fields -> now_field.name, 'null') NOT IN ('null', '""') AS has_live_value,
           COALESCE(e.working_fields -> 'custom_fields' -> now_field.name, 'null') NOT IN ('null', '""')
             AS has_held_value
    FROM entries e
    JOIN had_type h ON h.entry_id = e.id AND h.org_id = e.org_id
                   AND h.type_id <> e.type_definition_id
    JOIN field old_field ON old_field.type_id = h.type_id AND old_field.private
    JOIN field now_field ON now_field.type_id = e.type_definition_id AND NOT now_field.private
                        AND now_field.names && old_field.names
    JOIN type_definitions old_type ON old_type.id = h.type_id
    JOIN type_definitions now_type ON now_type.id = e.type_definition_id
    GROUP BY e.org_id, e.id, e.title, e.state, e.archived_at, e.custom_fields, e.working_fields,
             now_type.name, now_field.name
    ORDER BY has_live_value DESC, has_held_value DESC, e.org_id, e.id, now_field.name;
    ```

  - **No rows** means nothing to do. The query lists every site of the installation; `org_id` says which one a row belongs to.
  - **`has_live_value` true:** the field `field` holds a value now. If `state` is `published`, readers and the API can see it. Open the entry from **Content**, and look at that field. The query can't tell where the value came from, so decide whether it should be public. If not, clear or replace it, save, and choose **Publish changes** on a live page.
  - **`has_held_value` true:** the saved changes waiting on a live page hold one. Fix the field there, or choose **Discard the changes**, before anyone publishes them.
  - **Both false:** the field is empty now. An older version may still hold the value, as below.
  - **`in_trash` true:** nobody is served the entry. Fix it if you restore it, or delete it permanently.
  - **Clearing the field doesn't clear history.** If custom fields were edited after the move, those versions hold the value under the new type, so an `?as_of=` date from that time can show it and a restore can bring it back. Making the field private in the new type takes it out of `?as_of=`. Deleting the entry permanently does not remove its versions: Kiln keeps them as an audit record.
  - **Copies already taken are out of reach.** Mirrors, webhook receivers, search engines and CDNs may have the value. If it was a secret and the entry was live, treat it as disclosed and replace it.
  - **What the query can't see:** a private field that has since been deleted from the old type or made public there, and an entry that has been deleted permanently.

<a id="unpublished-event-live-page-upgrade"></a>

- **The `unpublished` event now describes the page as it was live, not the draft it became.** Before, a page with saved, unpublished changes sent those changes, and their address, when it was taken down.
  - **Webhook receivers:** withdraw the page at the `slug` in the payload. Don't store the payload as the current draft; read the document over the API for that. `state`, `updated_at` and the payload's shape are unchanged. The `archived` tombstone names the live address too ([Event names and payload](../webhooks.md)).
  - **Automation:** `{{title}}` and `{{slug}}` in a rule on `unpublished` are the live page's ([What a rule on unpublished sees](../automation.md)).
  - **Social posts:** a `social_post` rule on `unpublished`, `in_review` or any other event posts only while the document is published, so a rule on *is unpublished* stops posting and records `skipped` on `/editor/social`. Delete it, or change it to *is published*. If you relied on it to announce a withdrawal, post that by hand ([What is never posted](../social-posting.md#what-is-never-posted)).
  - **Look back:** receivers and social accounts may hold draft text sent before the upgrade. The console's delivery log keeps the payloads of recent deliveries.
  - No migration. Rolling back brings the old payload back.

<a id="stale-state-update-upgrade"></a>

- **An update is refused when the document was published, unpublished or archived after it was read.** Before, only another save in between refused it.
  - **API clients:** a `PATCH` or `update*` mutation reads and writes in one request, so this is rare. When it happens nothing is written, and the answer is the one another save in between already gave: `404` `not_found` on JSON:API, `result: null` with `code: "not_found"` on GraphQL. Read the document again; if it is still there, look at its `state` and resend. A client that sends `If-Match` gets a `412` as before.
  - **Overlay code and scripts:** `CMS.update_page` and the like, your own content types included, return `Ash.Error.Changes.StaleRecord` for a struct read before a publish, unpublish or archive. Use the record the workflow call returned, or read it again. `Ash.bulk_update` leaves such a row out of its result without an error.
  - **Actions that no longer take content:** `:publish_scheduled`, `:unpublish_scheduled`, `:archive_scheduled`, `:reindex_search_text`, `:set_embedding` and `:set_next_occurrence` refuse any content field, and the last three refuse an editor. Write content through `:update` ([overlay-contract.md](../overlay-contract.md)).
  - No migration. Rolling back is safe.

## Added

<a id="artifact-updated-at"></a>

- **The fired `json` artifact carries `updated_at`: when its document was last written, in the webhook payload's format (#3970, part of #3951).** A site that renders the artifact had nothing in the body to say how recent it was. It can now check that a body it fetched includes the edit a webhook announced, with the steps in [Tell how recent an artifact is](../headless-consumer-guide.md#tell-how-recent-an-artifact-is).
  - **Compare with "at or after".** The value can be later than the last webhook's, because some writes move it without sending one (a saved working copy, for example).
  - **It is not a content revision.** It can move while the content stays the same, and the body can change while it stays the same (an embedded fragment, a computed field, a setting). The `ETag` is what detects a changed body.
  - **It is optional.** A point-in-time read (`?as_of=`) never has it, and an artifact fired before this release lacks it until it is re-fired. It is never `null`. `GET /api/schema`, the exported types and the JavaScript client's `ArtifactDocument` declare it that way.
  - **Use the artifact's own value.** `/api/sync` also puts an `updated_at` beside the artifact; that one is the document's current time, and the body next to it may be older.
  - Why the format version moved: [ADR 0060](../decisions/0060-an-artifact-change-bumps-format-version-only-when-every-existing-document-needs-it.md). See the [upgrade note](#artifact-updated-at-upgrade).

<a id="readback-checks"></a>

- **Page checks (read-back checks): after a consumer's endpoint acknowledges a change, Kiln can request the page that site serves and record whether the change is there (#3973, #3975, #3951).** A 2xx says only that a webhook was received; a site can answer 200 and keep serving the old page. **Nothing is requested until an admin approves a page address.** The guide is [Check that the page really changed](../webhooks.md#check-that-the-page-really-changed).
  - **Approve an address.** On **Webhooks**, each Kiln-format endpoint has a **Page checks** section. **Add a page address** takes a content type, an address such as `https://www.example.com/{locale}/blog/{slug}`, and what the site does with a withdrawn page. A warning names the events the endpoint isn't sent, since those changes go unchecked. A save, or **Switch on**, is refused if another admin changed the address meanwhile. **Switch off** always works.
  - **What the page must carry.** `<meta name="kiln-revision" content="<document id>@<updated_at>">`, with `updated_at` copied from the content the page was rendered from (for the `json` artifact, [its own `updated_at`](#artifact-updated-at)). A page without the tag reads **Can't tell**, never **Change seen**.
  - **What is checked.** A publish (or bringing a document back from the trash live), an edit of a live document and a withdrawal (unpublishing, archiving or trashing a live document), each once per approved address. Documents only members can read, or behind a passphrase, are not checked, because Kiln asks as an anonymous visitor.
  - **When Kiln looks.** A few seconds after the 2xx, then at growing intervals until the page is right: ten looks over about two hours, plus one when the tenth is the first to find a withdrawn page gone. It sends one plain `GET` with no cookie or credential, follows no redirect, reads at most 256 KB, gives up after 30 seconds and sends each host at most one request every two seconds per node.
  - **What proves a withdrawal.** Either the page answers 404 or 410, twice and at least 30 seconds apart, at an address where Kiln last saw this document; or, where that was agreed, it carries `<document id>@withdrawn`. [ADR 0119](../decisions/0119-a-consumers-page-is-verified-only-by-a-revision-marker-it-shows-and-a-missing-marker-is-never-proof.md) says why a missing marker is never proof.
  - **Where the results are.** The item's governance page has **What consumer pages showed**: the newest 50 checks with their result, every look and the time taken as a range. The JSON export has them all as `readback_checks`; the CSV has none. `mix kiln.propagation` prints a `read-back` line per kind of change, `--kind update` for live edits included. Each check that ends emits `[:kiln_cms, :readback, :settled]` ([observability.md](../observability.md#read-back-checks)).
  - **What it can't see.** Each look is one anonymous request from Kiln's server; a CDN region, a browser cache or an open tab may still differ. A change that re-fires a document without writing it, such as an edit to an embedded fragment, opens no check. A redelivered webhook doesn't start a check again.
  - **What is kept.** Each look's time, HTTP status, reason and revision, never the page's content. Only admins of the site can read checks, and no person can write one. They are kept for 90 days (`config :kiln_cms, :readback, retention_days:`, compile-time), except the few a later withdrawal needs as proof of an address.
  - **Refused addresses, in your language.** The messages for a refused web address are now translated into Spanish and French, on the endpoint's URL as well.
  - A staging scrub switches a clone's addresses off (`readback_targets_deactivated`), so a clone never requests production's pages.
  - See the [upgrade note](#readback-checks-upgrade).

<a id="backups-encrypted-at-creation"></a>

- **Backups are encrypted when they are written (part of #3824, ADR 0112).** With `BACKUP_ENCRYPTION_KEY_FILE` (or `BACKUP_ENCRYPTION_KEY`) or `BACKUP_ENCRYPTION_RECIPIENT` (or its `_FILE`) set, every new backup's data files are age files to every configured key: the in-app dump and media parts (**Back up now**, schedules, console backups, the backups before an editor operation), the pre-migrate dump, and `scripts/backup.sh db`, `media` and `all`. With none set, nothing changes: same names, same bytes. The tools that decrypt these files shipped in 1.17.0, so every release that writes one can read it back, and so can the one before.
  - **Files.** Each is its plaintext name with `.age` added (`kiln-db-<stamp>.dump.age`, `kiln-media-<stamp>.part01.tar.gz.age`). Sidecar lines and manifest `sha256` are of the ciphertext, and each manifest entry adds `"encrypted": true` and `key_ids`, the full `sha256:` ids of every key. The off-site copy and every destination get the `.age` files. Backups taken before stay plaintext; nothing re-encrypts them.
  - **One decision per backup.** An in-app backup's start step reads the setting once and records the recipients (public keys only) in its work state; every later step seals to those, on whichever node runs it. Its log opens with "Encrypting this backup's files to N key(s): …" and the short ids. A backup resumed after the setting changed (on, off, other keys) is refused, "Resume refused: backup encryption … is set differently from when it started …": start a fresh backup. A recent dump is reused before migrations only when it matches the setting.
  - **Fail closed.** Configured but unusable (no ML-KEM-768 in the app, recipients that can't be read, more than 16 keys, no `age` 1.3 for `backup.sh`, a bad recipient) fails the backup at its start, before anything is written; a file that can't be sealed fails its step without a retry. Nothing is written in plaintext instead, and every message names the variable, never its value.
  - **How.** `pg_dump` and `tar` still write a plaintext file first, owner-only from the moment it is created: a dump written to a pipe has no data offsets, and `pg_restore -j` could not restore it in parallel. The file is checked (`pg_restore --list`, `tar -tzf`), encrypted into the `.age` file's own `.partial`, its size checked against the plaintext's, and only then is the plaintext removed and the `.age` file renamed into place. Before migrations, encrypting counts against `BACKUP_BEFORE_MIGRATE_TIMEOUT_MINUTES`.
  - **Disk.** Encrypting needs about twice a dump's size free, and a media set's size plus its largest part; the free-space checks of the app and `backup.sh` ask for that.
  - **`scripts/backup.sh`** reads the same four variables with the app's rules and needs `age` 1.3 or later and `age-keygen` on the host whenever one is set; it checks with a post-quantum round trip before it dumps. Recipients reach `age` through a pipe, and the key only `age-keygen -y`'s standard input, never a command line or a file. Cron needs the variables on its own line.
  - **Settings.** A set encryption row now carries the note **Applied to new backups** in place of **Not applied to backups yet**.
  - **Error reports.** A backup step's Sentry events now drop their stack frames' variables (`KilnCMS.Jobs.PrivateArgs.frames_private?/1`), since a frame can hold the plaintext being sealed; its arguments stay.
  - No migration. Upgrade order, the 16-key cap and the rollback hazard: [Upgrade notes](#backup-encryption-mixed-versions-upgrade). How to turn it on: [Encrypting backups](../backups.md#encrypting-backups).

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
  - [ADR 0117](../decisions/0117-a-security-notice-matches-on-its-affected-range-alone-and-patched-versions-are-only-displayed.md) records the rule for every notice: the affected range alone decides, and patched versions are only displayed. No migration, no setting. See *Security notices for Kiln* in [security-posture.md](../security-posture.md).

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

<a id="admin-allowlist-confirm"></a>

- **A narrowing admin allowlist waits for a confirmation (#2494).** Saving an admin allowlist that leaves out a network the current list allows no longer takes effect at once. Turning the list on and turning on **Also restrict sign-in** count the same way.
  - The current list keeps applying, and the page shows the new one as **waiting for confirmation**. Any site admin confirms it from an address on the new list with **Confirm new list**. Nobody can confirm from outside it, so a list that would lock you out never applies.
  - If nobody confirms within 10 minutes, the change lapses and the current list stays. **Discard** drops it at once. A new save replaces a pending list and restarts the window.
  - Widening the list or turning it off still applies immediately, and drops any pending list.
  - The security log records the held save (`admin_allowlist_changed`, `state: pending`), the confirmation (`admin_allowlist_confirmed`) and a discard. `KilnCMS.Release.admin_allowlist(clear: true)` also drops a pending list.
  - See [Confirming a change that narrows the list](../admin-allowlist.md#confirming-a-change-that-narrows-the-list) and the [upgrade note](#admin-allowlist-confirm-upgrade).

<a id="api-key-networks"></a>

- **API keys bound to their own networks (#2494).** When you create an API key at `/editor/api-keys`, you can list the addresses or CIDR ranges it may be used from: up to 100, with the same rules as the admin allowlist.
  - From any other address the key gets the same `401` as an unknown key, on JSON:API, GraphQL, `/mcp`, the change feed, `GET /api/graphql/schema.graphql`, `POST /api/keys/rotate` and the visual-editing bridge socket.
  - The security log records `api_key_network_refused` at most once per key per alert window.
  - The networks are fixed when the key is created, and a self-rotated key keeps them. A key with no networks works from anywhere, as before.
  - See *API keys (third-party access)* in [api.md](../api.md#api-keys-third-party-access) and the [upgrade note](#api-key-networks-upgrade).

<a id="redirects-csv"></a>

- **Export and import redirects as CSV (part of #2260).** An admin can download every redirect of the site, both the automatic ones from slug renames and the manual ones, as `path,locale,target_type,target_slug` (**Export CSV** on `/editor/redirects`, or `GET /editor/redirects/export.csv`), and import such a file back on the same page.
  - The preview shows which rows are new, would repoint an existing redirect, are unchanged, or are refused and why. Nothing is written until the admin confirms.
  - Import only adds or repoints, keyed on path and locale, and never deletes. Each row goes through the same checks and admin-only policy as the **Add redirect** form and the API.
  - Targets are named by slug in the row's locale, so a file moves between environments.
  - Limits: 1 MB and 2,000 rows per file. Cells are formula-guarded. No security event is recorded. No migration, no setting.
  - `docs/seo.md` also gains a summary of what redirects do today and what they don't yet do (hit counts, pattern rules). See [Export and import redirects as CSV](../seo.md#export-and-import-redirects-as-csv) and [What redirects do today](../seo.md#what-redirects-do-today).

<a id="sub-field-editor-inputs"></a>

- **Editor inputs for sub-fields (#2673).** A sub-field of a group (**Fields in each row**), or of a flexible field's item type (**Fields in each item**), now has the **Editor input** cards a top-level field has, where its row can draw the input.
  - A select can be a dropdown, radio buttons or a row of buttons. Plain text (`format: :plain`, set through field sync or a code interface) can be several lines or one. Each row draws the chosen input with inputs of its own.
  - A number sub-field keeps the number box (no slider in a row), an item's relationship sub-field keeps its search, and link fields still have no choice.
  - The schema export reports a chosen input as `x-kiln-widget` on the sub-field's property inside the row or item object.
  - Field sync files carrying a sub-field widget can't be imported by 1.17.x or older: see the [upgrade note](#sub-field-editor-inputs-upgrade). See [Editor inputs on sub-fields](../extending-content.md#editor-inputs-on-sub-fields).

<a id="registration-expiry"></a>

- **A site can turn away unconfirmed registrations automatically (#2515).** **Registrations → Settings** has a new field, **Turn away unconfirmed registrations after (days)**, 1 to 365, blank (*Never*) by default. Once a day, every waiting registration on the site whose applicant hasn't confirmed their address and registered more than that many days ago is rejected, so a wave of bot sign-ups clears itself.
  - **The account is always kept**, whatever **When you reject someone** says: an erasure can't be undone and takes a standing admin who saw it announced (ADR 0024). Nobody is emailed. A confirmed applicant is never touched, and one who confirms while the run is going is skipped, checked under the account's lock.
  - **Only a standing admin sets it**, a site admin or a platform admin: the rejections run daily, long after a temporary grant ends. A temporary admin sees the field greyed out and can still save the other settings. A change from one through `CMS.save_site_registration`, `update_site_registration` or `reset_site_registration` is refused with "can only be changed by a standing admin — a temporary admin cannot turn registrations away automatically".
  - Turning it on also turns away everyone already waiting longer than the number of days, at the next run. At most 1,000 rows per site per run, oldest first. The page's intro says when it is on.
  - Each row records *Registration rejected* (`registration_rejected`) with no person, `outcome` `kept` and the new metadata key `expired` `true`.
  - For developers: `SiteRegistration.expire_unconfirmed_after_days`, `RegistrationPolicy.settings/1`'s `expire_unconfirmed_after_days` key, `Registrations.expire_unconfirmed/2`, `Registrations.expiry_cap/0` and `Registrations.ExpiryWorker` (`run/0`, `enabled?/0`). `OrgMembership` `:expire_registration` (`Accounts.expire_registration/2`) is system-only: it admits the `:registration_expiry` system actor and nobody else, a platform admin included.
  - See *Turn away unconfirmed registrations automatically* in [account-administration.md](../account-administration.md#turn-away-unconfirmed-registrations-automatically), and the [upgrade note](#registration-expiry-upgrade).

<a id="registration-requeue"></a>

- **A registration the expiry turned away goes back in the queue once the applicant confirms their address (#2515).** The expiry rejects applicants for not confirming in time, not on anyone's judgement, so confirming later puts them back under **Waiting for approval** and the site's standing admins are told, as for any newly confirmed applicant. An admin's own rejection is never undone this way.
  - **Through the confirmation link, automatically.** Every expired registration of the applicant's goes back to waiting before the admins are told, so the notice, the email and the `registration_pending` alert cover it. Only the link does this: it asks for the password the applicant signed up with, so it proves the registrant as well as the mailbox. A password reset, a magic link, a single sign-on takeover or accepting an invitation with a password confirms the address but re-queues nothing, because whoever holds the mailbox may not be the person who registered.
  - **Ask to be considered again, on `/account`.** An applicant who confirmed one of those other ways sees "Your registration on (site) expired before your address was confirmed." with an **Ask to be considered again** button. It puts the row back ("You're back on the waiting list. An administrator will decide your registration."), records `registration_confirmed` (which raises the `registration_pending` alert) and tells the admins. An applicant still unconfirmed reads "Your registration on (site) expired because your email address wasn't confirmed. Confirm it to be considered again.", with the **Send a new confirmation email** button, which now also works when the expired registration is their only one.
  - **An invitation overrides an expiry**, whether it was sent before or after it: the expiry decided nothing about the person. An admin's rejection is still overruled only by a newer invitation.
  - **Turned away automatically.** On the **Rejected** tab, a row the expiry rejected carries that badge. An approval clears the mark.
  - Each re-queue records *Registration awaiting approval* (`registration_queued`) with the new metadata key `requeued` `true` and no `method`, so it raises no alert of its own. The person is the applicant when they asked, and none (the system) after the link.
  - For developers: `OrgMembership.expired_at` (not on any API), `OrgMembership` `:requeue_expired_registration` (`Accounts.requeue_expired_registration/2`), `Registrations.requeue_expired/1`, `Registrations.requeue_own/3` and `Registrations.expired?/1`; `Registrations.page/2` entries gain `expired?`, and the account export's `site_memberships` entries gain `expired_at`. The action admits the `:registration_expiry` system actor or the applicant on their own row, nobody else, a platform admin included. It refuses with `RegistrationRefused` reason `:not_expired` (a row not rejected by the expiry), `:unconfirmed` or `:erased`.
  - See *Turn away unconfirmed registrations automatically* in [account-administration.md](../account-administration.md#turn-away-unconfirmed-registrations-automatically), and the [upgrade note](#registration-expiry-upgrade).

## Changed

<a id="formulas-read-lists-change"></a>

- **Formulas, titles and slugs now read list fields instead of skipping them (#2682).** A formula, title template or slug pattern that read a list field used to treat it as empty. It now reads the items, as described in [Formulas read list fields](#formulas-read-lists).
  - Stored computed values are not backfilled: each record picks up the new value on its next save (or fire). The field page's formula note says so too.

<a id="security-log-metadata"></a>

- **The security logs show each event's details (#2843).** The site and instance security logs now list an event's stored metadata under its badge, labeled, with `via`, `change` and `level` values translated. For example, a two-step sign-in requirement change says whether it came from the server console and whether it weakened the requirement.
  - Only keys the event's type allows in this release are shown, values are capped at 200 characters, and everything is shown as text.
  - Both CSV exports (`/editor/security-log/export.csv`, `/editor/instance-security-log/export.csv`) have a new last column, `metadata`, holding the same allowlisted keys as a JSON object (alphabetical keys, `{}` when none). Values are as stored, not translated.
  - See [Download the log as CSV](../security-events.md#download-the-log-as-csv) and the [upgrade note](#security-log-metadata-upgrade).

<a id="code-resolve-reads-no-passkeys"></a>

- **The second-factor code prompts no longer read the account's passkeys on each code (#2829).** A code typed at `/sign-in/verify` or sent to `POST /api/auth/sign_in/verify` used to load every passkey on the account, which nothing on that route uses. It now reads only the account row; the step-up and the prompt page still count passkeys.
  - No visible change, no setting, no migration.
  - A browser test now covers the passkey step-up on the second-factor prompt end to end (e2e only).

<a id="reject-dialog-predicts-erasure"></a>

- **On a site that erases unconfirmed applicants it rejects, the reject dialog now says whether each account is erased or kept (#2515).** It used to say "erased if it's used for nothing besides this registration, and kept otherwise; you'll see which".
  - A single row reads "The account is erased: …" or "The account is kept, since it's used for more than this registration, …". **Reject selected** says how many of the selected accounts are erased and how many kept, or "No account is erased; every one is kept."
  - The answer is worked out when the list loads, never with the reason an account is kept (it may be on another site). The rejection still checks again when you confirm, and the message afterwards says what happened. A row the dialog said is kept is never erased, even if it has become erasable since.
  - `Registrations.page/2` takes `predict_erasure: true` and sets each entry's new `erases?`; `bulk_reject/3` takes `:erase_ids` to limit erasure to those rows. `Registrations.Erasure.advisory_erasable_ids/2` is the batched, unlocked check behind it: advisory only, never for a decision.
  - See [Erase unconfirmed applicants you reject](../account-administration.md#erase-unconfirmed-applicants-you-reject).

<a id="notification-links-same-console"></a>

- **A registration notice or a security log retention notice opens in place when you read it on the console it links to (#2515).** These notices link to a site's own console host, and the bell and the inbox followed them with a full page load even on that same console. They now navigate live when the link's scheme, host and port are the current console's, and keep the full page load for another console. `KilnCMS.Notifications.Link.destination/2` makes the choice for both.

<a id="team-readers"></a>

- **Team lists viewers with no custom role apart, under Readers (ADR 0118).** The page used to load every membership of the site into one list. Members now holds the people with something to manage: admins, editors, anyone with a live temporary tier, and anyone with a custom role.
  - Readers shows the newest 50 with the total, loads 50 more at a time, and can be searched by email. Each row has the same Edit and remove buttons.
  - Giving a reader a higher tier or a custom role moves them to Members.
  - No migration and no change to anyone's access. It prepares for every sign-up getting a membership on its site, which is not in this release.
  - See *Check a team member's role on this site* in [account-administration.md](../account-administration.md).

<a id="site-sso-plain-viewer"></a>

- **A site's own single sign-on no longer refuses someone whose only membership elsewhere is a plain viewer one (ADR 0118).** Plain means *Viewer*, with no live temporary tier, audiences, custom role, scopes or field grants: it reads what any visitor reads.
  - This takes effect on upgrade for viewers other sites already have, such as approved registrations and accounts another site's single sign-on created. They sign in and hold nothing on this site until it gives them a membership.
  - A registration waiting or rejected on another site is judged the same way. Any other membership elsewhere still refuses. The rule is checked at every sign-in, so a membership that gains a tier or an audience refuses from the next one.
  - See *What a site's provider may do* in [sso.md](../sso.md).

<a id="publish-stamps-updated-at-once"></a>

- **Publishing, unpublishing or archiving a document stamps its `updated_at` once (part of #3951).** Each of these also records, in a second write, which version is live. That write is bookkeeping, but it used to move `updated_at` again, moments after the change itself. It now leaves the value alone, as re-indexing already did.
  - `updated_at` is therefore the time of the publish, unpublish or archive itself, everywhere it is shown: the APIs, webhook payloads, the `json` artifact, `dateModified` and feeds. The same goes for a scheduled publish or expiry, and for publishing the held changes of a live document.
  - Stored values are not rewritten. Nothing to configure and no migration.

<a id="open-page-temporary-role"></a>

- **An open console page closes or reloads by itself when the temporary role it was opened with ends.** If the person's own role can't open the page, it goes to the access-denied page with "Your temporary access has ended." Otherwise it reloads as the remaining role.
  - The content editor, the SEO bulk editor, the form builder, the in-context editor and the Presentation console stay open with unsaved work the remaining role may still save. A page that closes loses what was not saved, without asking, so save before the role ends.
  - If the database does not answer, the page says so and saves nothing until it does. The content editor keeps what is typed meanwhile.
  - An overlay page that needs a platform admin adds `on_mount {KilnCMSWeb.RoleExpiry, :platform}`; see *Plugin console pages when a temporary role ends* in [plugin-extensibility.md](../plugin-extensibility.md). Other plugin pages need no change.
  - See [What happens to an open page when a temporary role ends](../account-administration.md#what-happens-to-an-open-page-when-a-temporary-role-ends).

## Fixed

<a id="posture-registration-pending"></a>

- **The "Security alerts reach someone" posture check no longer counts Registration waiting as carried by bell or email (#2515).** The `registration_pending` alert goes only by webhook: the site's admins hear about a waiting registration through the registration notice instead, which goes to its standing admins whatever the alert settings say.
  - The kind now reaches someone when an endpoint subscribes to it, or when the registration notice has a recipient (a standing platform admin, or a member whose standing role on the site is admin). A site where it reaches nobody reads **Review**, with **Fix** on **Team**. Before, a site whose admins got bell alerts passed even with no one to get the notice, and a webhook-only site read **Review** for it even when its standing admins got the notice.
  - A site whose only kind on is **Registration waiting** is no longer "every alert kind unticked".
  - The check's facts gain `webhook_only_kinds`, `registration_notice_recipients` and `unheard_webhook_only_kinds`; `uncovered_kinds` no longer counts webhook-only kinds. `KilnCMS.Security.Alerts.webhook_only_kinds/0` lists them.
  - See *Security alerts* in [security-posture.md](../security-posture.md#security-alerts).

<a id="document-notes-thread-order"></a>

- **The content editor's Document notes list comment threads in time order.** The threads were sorted by their first comment's `inserted_at` without a `DateTime` sorter, so Elixir compared the timestamps field by field, the day before the month and the microsecond before the minute and second. A thread from 1 February could show above one from 31 January, and two threads started within the same hour could swap. They are now sorted as times, oldest first. Comments inside a thread were always in order, and no stored data changes.

<a id="editor-keeps-unsaved-card-edits"></a>

- **The content editor keeps unsaved related-record edits through a reload, a version restore and a field takeover, and keeps unsaved Settings through a takeover ([#3770](https://github.com/The-Verscienta/kiln_cms/issues/3770), [#3771](https://github.com/The-Verscienta/kiln_cms/issues/3771)).** This is about the cards a reference field opens when *Let editors edit the related record here* is on, and about the settings of a live document that wait for **Save draft**.
  - **Restore and Reload latest go ahead when nothing would be lost.** A card whose record is still in the field keeps its unsaved edits. Before, any card with unsaved edits stopped both, even one in a field hidden by a condition, where nobody could see what to save.
  - **When a card's record would leave the field, the page is left as it is.** A strip above the form names the fields and offers **Discard those changes**, which drops those cards' edits and nothing else. Save the card or discard, then restore or reload again.
  - **Taking over a field follows the same rule.** It used to reload the page and drop a card whose record had left the field, along with any unsaved Settings on a live document. Now the Settings stay on screen over the other person's text. If a saved setting changed too, the *Someone else saved changes to this content* banner shows and your Settings stay in the form.
  - **A Save stopped by a card in a field that is hidden right now says so.** It used to say *Fix it below* with nothing below. It now names the field and offers the same **Discard those changes**.
  - **A Save sent while the conflict banner is up is refused with the reason.** **Reload latest** is the way on.
  - No migration, no setting and no API change.
  - See *When a co-editor saves while you have the document open* in [working-copy.md](../working-copy.md#when-a-co-editor-saves-while-you-have-the-document-open) and *Edit related records in place* in [extending-content.md](../extending-content.md#edit-related-records-in-place).

<a id="editor-stale-focused-field"></a>

- **The content editor no longer saves an old value over a colleague's work from the field you are in, or from a date ([#3877](https://github.com/The-Verscienta/kiln_cms/issues/3877)).** When a colleague saved while you had the same document open, or your connection dropped and came back, the rest of the form was brought up to date but two things could stay behind: the field with the cursor in it, and the dates in Settings. They went on showing the old value, and the next keystroke saved it over the colleague's.
  - **A field with nothing unsent in it now takes the saved value,** with the cursor still in it, and a screen reader is told that it changed. Before, some fields stopped with the conflict banner even when you had typed nothing, and others, such as a custom field, a field inside a column or a field of a table or gallery block, were not noticed at all.
  - **Typing that hasn't been sent yet stays.** If the colleague changed that same field, the *Someone else saved changes to this content* banner shows and saving is paused. Autosave now waits for **Reload latest** in every conflict.
  - **Typing through a short connection drop is saved when nobody changed that field.** If somebody did, it stays on screen under the banner, and it is held again if the connection drops a second time.
  - **The dates in Settings follow the saved value,** after a reconnect and with the collaborative-editing prototype on too. A save that leaves a date alone no longer resets one you are halfway through.
  - **A half-typed date that has to go is announced:** *A date you had only half typed was cleared, because this page was updated. Check the dates in Settings.*
  - **You may see *…so that edit was not applied* in more places.** The check behind that message now covers the form's fields with collaborative editing on. A **Save** that meets a colleague's save partway stops with it too, instead of writing the old settings back.
  - No migration, no setting and no API change.
  - See *When a co-editor saves while you have the document open* and *When your connection drops while you are editing* in [working-copy.md](../working-copy.md#when-your-connection-drops-while-you-are-editing).

<a id="editor-offline-text"></a>

- **Text typed in the content editor while the connection is down is no longer lost ([#3972](https://github.com/The-Verscienta/kiln_cms/issues/3972)).** After a reconnect the page showed the saved version again, and only the field with the cursor in it kept its text. What you had typed in any other field was gone without a message, and so was text the server had received but not saved yet. A rich-text block was replaced with a colleague's version if they had saved.
  - **Nobody else saved:** your text comes back in every field and rich-text block and is saved as usual. Settings of a live document, and content that does not autosave, still wait for you to save. A new order of related content is kept too.
  - **Someone else saved meanwhile:** the *Someone else saved changes to this content* banner shows, with the form and the rich text as you had them. Nothing is saved over their version until you have copied what you need and clicked **Reload latest**. If your cursor is still in the only field you changed and they changed another, both changes are kept, as before.
  - **A page that was already showing the banner** keeps it, and your text, through another drop.
  - **A role change or a server restart** no longer costs you unsaved text while you may still edit the content. This includes text typed in the seconds after the server closed the connection. If the server is up but can't open the page yet, the page keeps your text and tries again by itself, less and less often, at most about 30 seconds apart.
  - **Leaving the page asks first** when it holds text typed offline, rich text included.
  - **What can't come back is announced:** *The connection dropped before all of your changes were saved, and some could not be restored. Check your text, and any blocks or related items you added, moved or removed.* This covers blocks added, moved or removed since the last save, unsaved edits in a related record's card, text in the Markdown view, a half-written comment, AI instruction or new category name, and what you had entered for a new task or picked for a release.
  - **Tabs opened before the upgrade:** text in form fields comes back in them too. Rich text there follows the old rule, so a colleague's save still replaces it, with a message, until the page is loaded again.
  - A reconnecting content editor no longer counts as activity for the idle sign-out.
  - No migration, no setting and no API change.
  - See *When your connection drops while you are editing* in [working-copy.md](../working-copy.md#when-your-connection-drops-while-you-are-editing).

<a id="publish-during-field-change"></a>

- **Publishing, unpublishing or archiving while a custom field is being renamed or reshaped no longer loses the field's value ([#3876](https://github.com/The-Verscienta/kiln_cms/issues/3876)).** These actions could load a record before the field change, wait for it to finish, and then write the values they had loaded back over the rewritten ones. The renamed value was gone.
  - **Publish, unpublish and archive, scheduled ones included,** now lock the record first, and work from the values it holds then and from the fields as they are then. They are not refused because a field changed. A publish that names a version (`If-Match`, `expectedLockVersion`) is still refused when the record moved on.
  - **A pending draft is folded in under the new name** when its page is unpublished or archived. Before, the rename could look like a conflict, and the draft's custom fields were dropped.
  - **A required field that was just renamed no longer counts as empty** in a publish that started before the rename.
  - **Shared fields on translations.** Renaming a shared field while its values were being copied could remove the renamed value from every translation, or leave translations without the source's latest one. The copy now notices that the fields changed and its job runs again.
  - The daily computed-field refresh, the media re-snapshot and `mix kiln.fields.convert` already refused a record that had changed since they read it; tests now pin that for a rename.
  - No migration, no setting and no API change. See *When the live page changes under a draft* in [working-copy.md](../working-copy.md#when-the-live-page-changes-under-a-draft) and [localization-workflows.md](../localization-workflows.md#what-happens-and-when).

<a id="first-value-field-change"></a>

- **A custom field's first value, saved while the field is being renamed, reshaped or deleted, is now refused instead of silently lost ([#3875](https://github.com/The-Verscienta/kiln_cms/issues/3875)).** The field change rewrites the records that hold a value. A record with none was invisible to it, so a first value saved there at that moment stayed under a name no field has, and the next save dropped it.
  - **In the editor** you see *This content changed elsewhere. Reload to get the latest before saving.* and your text stays in the form. Copy it, click **Reload latest** and enter it in the renamed field. **The value is not moved to the new name for you.** A save that reaches the database before the field change is not refused, and its value is moved with the rest.
  - **Over the API** an update gets the usual stale-record error (JSON:API `409`, code `invalid_state_transition`; the same code in GraphQL). Read the record and its fields again, then resend. A create gets an error on `custom_fields`: *The fields of this content type were changed while you were saving. Save again.* In the editor, a new draft that can't be created for this reason shows *Couldn't create the draft. Try again.*
  - **The wait is at most ten seconds in all,** not ten for each field, and then the save is refused the same way. A version restore, a write of several records at once and a write inside a transaction its caller opened are refused at once instead of waiting.
  - **Publish, unpublish and archive are not refused.** A computed value or a default the record didn't have yet may be left out, and the next save fills it in.
  - **An item saved while its item type is being deleted** from a flexible field is refused too, instead of staying behind without a type.
  - **Importing field definitions** takes its locks before it writes. If saves or another field change keep it waiting for ten seconds in all, it writes nothing and says *content that uses these fields is being saved, or another field change is running. Nothing was changed; try again in a moment*. `mix kiln.join.retire` does the same. Postgres can still stop a retire, or a save that changes references, with a deadlock error when the two meet; nothing was written, so run it again.
  - **Ordinary saves cost nothing more.** A save that gives a field its first value runs two extra queries, however many fields are new.
  - No migration and no setting; for a rolling deploy see the [upgrade note](#first-value-field-change-upgrade). See *What a save meets while a field changes* in [extending-content.md](../extending-content.md#what-a-save-meets-while-a-field-changes) and [ADR 0120](../decisions/0120-a-save-that-gives-a-custom-field-its-first-value-shares-a-lock-with-that-fields-rename-and-is-refused-not-moved.md).

## Security

<a id="private-custom-fields-readable"></a>

- **Values of private custom fields could be read without signing in: through a filter or sort on the whole `custom_fields` map, `?as_of=` reads, GraphQL subscriptions, the provenance manifest, and entries moved to another type.** Affects 1.5.0 up to 1.17.x. Below editor, only the fields a type declares as public are served, filtered, sorted, pushed or signed. An entry that changes type leaves a private value behind unless the new field is private too. Entries moved before the upgrade are not cleaned up: run the query under [Upgrade notes](#moved-entries-check-upgrade). See also [what API clients get](#custom-fields-read-below-editor-upgrade). ([GHSA-4mf2-25jx-gfxj](https://github.com/The-Verscienta/kiln_cms/security/advisories/GHSA-4mf2-25jx-gfxj))

<a id="field-limited-editors"></a>

- **An editor limited to certain fields could get around the limit, by changing an entry's type, restoring a version, or on an archived type, and could learn a hidden field's value from the answer to a write.** Affects 0.5.0 up to 1.17.x, on sites that use field grants. A hidden field is refused whatever is sent for it, a change of type is held to both types' grants, history is shown by the type of its day, and grants on archived types apply. Clients may need a change: see [Upgrade notes](#custom-fields-write-limits-upgrade).

<a id="unpublished-event-carried-draft"></a>

- **Taking down a page with saved, unpublished changes sent those changes to `unpublished` webhooks, automation rules and social posts.** Affects 0.8.0 up to 1.17.x. The event now describes the page as it was live, and only a published document is announced socially. See [Upgrade notes](#unpublished-event-live-page-upgrade). ([GHSA-qmh7-8wg7-4wc4](https://github.com/The-Verscienta/kiln_cms/security/advisories/GHSA-qmh7-8wg7-4wc4))

<a id="unpublish-date-on-live-page"></a>

- **An editor without publish permission could set an unpublish date on a live page, by sending an update based on a copy read while it was a draft.** Affects 1.9.0 up to 1.17.x. An update is refused when the document's state changed since it was read. See [Upgrade notes](#stale-state-update-upgrade). ([GHSA-54q6-q8jh-pmhh](https://github.com/The-Verscienta/kiln_cms/security/advisories/GHSA-54q6-q8jh-pmhh))

<a id="console-pages-outlived-a-temporary-role"></a>

- **A console page opened with a temporary role kept working after the role ended, until it was reloaded.** Affects 0.9.0 up to 1.17.x. An open page is now checked again the moment the role ends: see [the entry under Changed](#open-page-temporary-role). ([GHSA-45wh-9v3m-487p](https://github.com/The-Verscienta/kiln_cms/security/advisories/GHSA-45wh-9v3m-487p))

<a id="registration-blocked-site-sso"></a>

- **A registration made on one site with someone's address could block that person from another site's own single sign-on.** Affects 1.9.0 up to 1.17.x, on installations with more than one site. A waiting or rejected registration elsewhere now counts only if it carries something, such as an audience or a custom role. Nothing to do on upgrade. ([GHSA-cfm8-x8qg-69cx](https://github.com/The-Verscienta/kiln_cms/security/advisories/GHSA-cfm8-x8qg-69cx))
