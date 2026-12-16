# KilnCMS Unreleased — full release notes

The long-form entries behind the Unreleased section of
[CHANGELOG.md](../../CHANGELOG.md), as they were written when each change
merged. `CHANGELOG.md` carries the one-line summary of each; this file
carries the reasoning.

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

<a id="audiences-changed-event"></a>

- **Audience changes are in the security log (#3395).** A member's audiences on a site gate what they can read, but changing them left no trace: the role events skip audience-only edits, so nobody could tell who granted or removed gated access, or when, and a lost set could only be recovered from a backup. Each change now records `audiences_changed` in that site's log ("Audiences changed" on **Security log**), in the same transaction as the change.
  - **What it says.** The person is the admin who made the change (none for billing); the target is the account. `added` and `removed` are what changed, and `audiences` and `previous_audiences` are the whole set after and before; a list too long for one value keeps whole names and ends in how many were left out (`…+3`). `via` says which write it was: `console` (the audiences panel, including the first membership it gives an account that had none), `edit` (a membership edit), `create` (a new membership with audiences), `billing` (the paid-membership recompute) or `legacy_carry` (an account from before multi-site memberships got its first membership, with the audiences it already held).
  - **What it doesn't record.** A save that leaves the set as it was, an approved registration (approval doesn't change audiences), erasure, and the account-wide `User.audiences` column, which no access check reads.
  - Raises no security alert. No migration, no setting. See [security-events.md](../security-events.md).

## Changed

<a id="relay-visitor-ip-and-honeypot-docs"></a>

- **The human verification guide covers relayed form submissions and the honeypot's one tell (part of #2503).** Docs only; nothing about how forms answer changed.
  - **A server that relays submissions.** A front end whose server posts form submissions to Kiln for the browser made Kiln see the server's address for every visitor: all relayed submissions shared one per-address `:form` rate-limit bucket, and with `send_remote_ip` on the provider was sent the server's address. The new section *A server that relays submissions* in [human-verification.md](../human-verification.md) says how to pass the visitor's address on: the relay appends the address its visitor connected from to `X-Forwarded-For` (never a header the browser sent), and the operator lists the relay and every proxy in front of Kiln in `TRUSTED_PROXIES`. With `TRUSTED_PROXIES` unset, `X-Forwarded-For` is ignored; where `CLIENT_IP_HEADER` is honoured (Fly.io, Railway, DigitalOcean App Platform) the platform's header wins and names the relay.
  - **The honeypot.** A submission that trips the honeypot answers `"verified"` with any token and `"held"` without one, as a real submission would, except that a real submission with a junk token gets the `422`. A bot that sends junk can therefore tell the two apart. The guide and `KilnCMSWeb.FormController`'s moduledoc now say so, where they used to say bots learn nothing; the [threat model](../threat-model.md) already kept it as a known residual.
  - No new settings, no upgrade step.

## Fixed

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

<a id="trashed-media-refuses-edits"></a>

- **A trashed media item refuses edits (#2891).** Before, a media library details panel opened before someone trashed the item still saved: it said *Saved details.*, the trashed item changed, and a changed alt text re-fired every page that uses it. The same race applied to JSON:API `PATCH /api/json/media-items/:id` and GraphQL `updateMediaItem`.
  - `KilnCMS.CMS.MediaItem`'s `:update` and `:update_metadata` now take only a row that is out of the trash ([ADR 0052](../decisions/0052-a-trashed-content-row-refuses-every-update-by-default-through-a-row-filter.md), amended).
  - **Media library.** Saving details, changing tags, setting the focal point or rotating an item someone trashed says *This item was moved to the trash or deleted.*, closes the panel and reloads the library without the item. Nothing is saved. To edit it, restore it from the media trash first.
  - **APIs.** The race answers 404 not-found, the same answer a trashed id already got, and writes nothing. One exception remains: an API write carrying only tag arguments that races a trash still writes the tags, and so does the media library's bulk tagging. See [trash.md](../trash.md).
  - **Code** calling `CMS.update_media_item` or `CMS.update_media_item_metadata` on a struct loaded before a trash now gets an `Ash.Error.Invalid` holding `Ash.Error.Changes.StaleRecord`.
  - No migration.

<a id="editor-coeditor-gaps"></a>

- **Editor: co-editor gaps after #2775 and #2777 (#3285).**
  - **Mark reviewed** and a new **Parent** now tell the other open editors of the document, as a Save does. An idle editor redraws its health pill, parent and version list at once, instead of waiting for its own next save. Neither write moves the version a save is checked against, so a co-editor with unsaved text gets no banner from them.
  - When **Discard the changes** is refused, text still waiting for autosave gets its autosave back. It used to stay unsaved until the next keystroke.
  - On a live document with unsaved Settings, a co-editor who only sets, changes or removes the access passphrase now counts as changing a setting. You get the *Someone else saved changes* banner, not a rebuild whose next Save would post the old lock state. The check compares the passphrase's fingerprint, never the hash.
  - Intended and now documented: a **Publish** refused from the *Someone changed the live page* panel or the change-severity question has already saved pending text into the working copy. Nothing is published or lost ([working-copy.md](../working-copy.md)).
  - No migration, no new strings.

<a id="collab-solo-tab-election"></a>

- **Collaboration: single-user fallback tabs leave the persister election (#3387).** Only with the collaborative-editing prototype on (`:collab_prototype`, off in production builds). Since #2772, a tab whose rich-text blocks can't join the collaborative room edits in single-user editors and saves its own form. Other tabs still counted it when they elected the one tab that saves the room's text. With the lowest user id it won, and the room's text went unsaved while everyone else showed "Synced live".
  - Such a tab is now marked `solo` in presence (`KilnCMSWeb.Presence.mark_solo/4`). The election, and the "is collaboration active" check, skip users whose every open tab is solo. A user with any tab still in the room still stands. Solo tabs stay in the "N editing" roster. A presence entry from an older node during a rolling deploy has no flag and counts as before.
  - Known and not fixed: the room's server-side checkpoint, written when the last room client leaves, doesn't wait for a solo tab. It can replace the rich-text bodies a solo tab saved just before (they stay in version history). The solo tab's next save then shows the conflict banner ([collaborative-editing-spike.md](../collaborative-editing-spike.md)).
  - No migration.

<a id="working-copy-rebase-follows-the-copy"></a>

- **Publishing a working copy no longer reports a false conflict after a cleared reference or a shared-field sync rewrote it (#3373).** A working copy records, for each field it holds, a fingerprint of the value it was based on, so *Publish changes* can tell an edit made in the copy from one made to the live entry since. Two background rewrites change both the live value and the copy's: purging a record that an `on_target_delete: :clear` reference field points at, and copying a shared field from the source locale to its translations. Both moved the recorded base only when it matched the old live value.
  - A copy that had never changed the field, while the live entry had moved on, records the value it holds as its base. After such a rewrite that base matched neither side, and publishing the copy stopped on a conflict nobody made.
  - Both rewrites now move the base the way a field rename already did (`KilnCMS.CMS.WorkingCopy.rebase/5`). A base that matched the held value moves to the rewritten held value, so publishing keeps the live value. A base that matched the live value moves to the new live value. Any other base was already a conflict and stays one. Fields the copy does not hold behave as before.
  - No migration, no upgrade step. Copies already stuck on such a conflict still show it; resolve it in the editor as before.

<a id="rename-moves-grants-and-saved-views"></a>

- **Renaming a custom field keeps its grants and saved views (#3374).** Per-field grants (`field_grants`, `field_read_grants`) and the content list's saved views name a custom field by its key. A rename moved the stored values (#2744, #3372) but not these, so the renamed field fell out of them: an editor whose write grant listed the field could no longer write it, a read grant that kept a private field visible stopped keeping it visible, and saved views filtering or sorting on the field turned stale.
  - **What a rename now moves**, in the same transaction (`KilnCMS.CMS.Changes.RenameFieldReferences`): the grants of the site's roles and memberships; the user-level grants of accounts on the default site that hold no membership on another site; the `cf` conditions and field sort of the site's saved views of that type; and every account's chosen content-list columns for that site and type (`content_list_columns`), so a renamed column stays in the list. Only rows that actually name the field are locked and rewritten.
  - Entries under the field move too, such as a group's sub-fields and a flexible field's item types. A sub-field or item-type rename moves its own entry. An entry that already names the new key is not duplicated.
  - These rewrites run as system writes, so a site admin's rename reaches roles too, and no one's session is ended. If they fail, the rename is refused with the fields admin's existing *Couldn't save the field: …* message and nothing changes. Deleting a field still leaves grants as they are.
  - **Not moved:** saved views that don't name a type, and the user-level grants of accounts that are members of another site. Those grants apply on every site, so moving them could change access elsewhere.
  - No migration, no upgrade step. Grants or views already stranded by an earlier rename are not repaired: re-tick them on the team screen or re-save the view. See **Rename / retire** in [extending-content.md](../extending-content.md).

<a id="settings-read-checkout-exit"></a>

- **A settings read whose connection checkout exits degrades (#3314).** `KilnCMS.OrgSettings` resolves every per-org settings row (branding, code injection, feeds, session and security policies…) and degrades to the caller's fallback when the read fails, for one request and uncached. It rescued raises only. When the connection's owner or the pool went away while the read queued, the connection checkout *exits* instead. That exit crashed the request or LiveView mount, and when the read ran on the cache's courier every caller waiting on the same key was re-raised the exit and crashed too.
  - That exit shape is now treated as the infrastructure failure it is: logged ("… lookup failed, serving the fallback"), not cached, answered with the fallback. Other exits are not read failures and still propagate.
  - It is rare in production; the test suite's sandbox hits it when a test's owner exits mid-read. Test support also now resets the default org's cached custom-field definitions between tests. No migration, no upgrade step.

<a id="refused-dropdown-snaps-back"></a>

- **A refused dropdown change now snaps back in the browser (#3792).** On a reference field shown as a dropdown with record cards, choosing another record while the current one's card has unsaved edits is refused. Since 1.16.0 (#3253) the editor said so, but the dropdown kept showing the refused record while the field still held the old one: LiveView does not move a focused `<select>` back to the server's option. The dropdown now returns to the record it holds. Nothing was ever saved wrongly; Save always kept the old record.
