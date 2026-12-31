# KilnCMS Unreleased — full release notes

The long-form entries behind the Unreleased section of
[CHANGELOG.md](../../CHANGELOG.md), as they were written when each change
merged. `CHANGELOG.md` carries the one-line summary of each; this file
carries the reasoning.

## Added

<a id="unpublished-changes-filter"></a>

- **The content list can show only published content that has unpublished changes.** A live document edited since it was published was marked *edited since publishing* on its row, but nothing gathered those rows, so an editor had to page through the list to find changes still waiting for **Publish changes**.
  - **Unpublished changes** is a new built-in view above the list, and **Only published with unpublished changes** a checkbox under **More filters**, which combines with type, author, tag and the rest. In the URL it is `/editor?unpublished_changes=1`. It can be saved as a view, and the CSV and JSON export follows it.
  - It covers every content type. A row leaves the list once its changes are published or discarded. No migration.
  - See [The working copy of a live document](../working-copy.md#using-it).

## Fixed

<a id="backup-malformed-sidecar"></a>

- **A cron backup beside a malformed checksum sidecar no longer counts as good (follow-up to #4099).** `scripts/restore.sh` refuses a dump, a single media archive or a set of parts when a line of its `.sha256` has a path or is blank, or when it doesn't list exactly the backup's files. The import of cron's backups only logged a warning, so History showed such a backup as Succeeded, it counted in the backup status, and retention could keep it as the last good backup while an older restorable one aged out. It now imports as Failed, "malformed checksum sidecar", also when `manifest.json` says the run succeeded.
  - **Already imported.** Judged again on the next import, and again after a repair, as for an empty sidecar in 1.19.0. The app reads each sidecar once after a restart, then only when it or the files beside it change. Only the status, error and log of imported rows change; backups the app made are not touched.
  - **Retention** keeps the older good backup until a newer good one exists, even once the refused one is repaired, and also the refused one, so a few more files may stay on disk. A missing sidecar is treated as before, and one the app can't read changes nothing.
  - **Import** of a backup that `manifest.json` doesn't name now waits until an empty or malformed sidecar is 10 minutes old, because it may still be being written.
  - **After the upgrade** cron backups may change from Succeeded to Failed in History, all of them if your own script writes paths into the sidecars, and the backup status may show a component as failed or stale. Admins get the usual failure report for those that ended less than 48 hours ago. After a rollback to 1.19.0 the rows stay Failed, also once repaired.
  - See [A backup with an empty or malformed checksum sidecar](../backups.md#a-backup-with-an-empty-or-malformed-checksum-sidecar).


