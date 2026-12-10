# KilnCMS Unreleased — full release notes

The long-form entries behind the Unreleased section of
[CHANGELOG.md](../../CHANGELOG.md), as they were written when each change
merged. `CHANGELOG.md` carries the one-line summary of each; this file
carries the reasoning.



## Upgrade notes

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

## Added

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
