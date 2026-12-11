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

<a id="webdav-reserved-kind-upgrade"></a>

- **The `webdav` destination kind is now Kiln's own (part of #2222).** `webdav` joins `local`, `rclone`, `s3` and `sftp` as a kind no plugin can register. A plugin's backup destination of kind `webdav` is displaced by Kiln's adapter, and `mix kiln.plugins.doctor` reports it: "…: backup destination … takes the kind "webdav" of one of Kiln's own destinations". The destinations that plugin saved are read by Kiln's adapter from then on. Their settings don't match its fields (`url` and `username`, secret `password`), so saving, Test and every backup to them fail with a settings error.
  - **Who is affected.** Only installs with a plugin that registers a backup destination of kind `webdav`.
  - **What to do.** Write down each such destination's server, folder and account, delete it on **Backups → Destinations**, and add it again under **WebDAV server** ([Back up to a WebDAV server](../backups.md#back-up-to-a-webdav-server)). A server on your own network also needs its host in `BACKUP_WEBDAV_PRIVATE_HOSTS`.
  - **Rolling back.** Safe: there is no migration. A release without the adapter treats a WebDAV destination as one whose plugin was removed, and each backup records it failed until it is disabled or deleted ([Rolling back past WebDAV destinations](../releasing.md#rolling-back-past-webdav-destinations)).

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

## Fixed

<a id="record-cards-autosave-after-stopped-cascade"></a>

- **Text waiting for the autosave is saved after a record card stops a save or publish (#3251).** Before a save, publish or Move to trash, the editor saves each record card with unsaved edits and cancels the page's pending autosave so it can't write the parent halfway through. When a card failed and stopped the run, the autosave stayed cancelled, and the page's waiting text was not saved until the next keystroke. A stopped run now restarts the autosave timer when the page still had text waiting, and leaves a page with nothing waiting as it was.

