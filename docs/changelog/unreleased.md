# KilnCMS Unreleased — full release notes

The long-form entries behind the Unreleased section of
[CHANGELOG.md](../../CHANGELOG.md), as they were written when each change
merged. `CHANGELOG.md` carries the one-line summary of each; this file
carries the reasoning.

## Fixed

<a id="backup-malformed-sidecar"></a>

- **A cron backup beside a malformed checksum sidecar no longer counts as good (follow-up to #4099).** `scripts/restore.sh` refuses a dump, a single media archive or a set of parts when a line of its `.sha256` has a path or is blank, or when it doesn't list exactly the backup's files. The import of cron's backups only logged a warning, so History showed such a backup as Succeeded, it counted in the backup status, and retention could keep it as the last good backup while an older restorable one aged out. It now imports as Failed, "malformed checksum sidecar", also when `manifest.json` says the run succeeded.
  - **Already imported.** Judged again on the next import, and again after a repair, as for an empty sidecar in 1.19.0. The app reads each sidecar once after a restart, then only when it or the files beside it change. Only the status, error and log of imported rows change; backups the app made are not touched.
  - **Retention** keeps the older good backup until a newer good one exists, even once the refused one is repaired, and also the refused one, so a few more files may stay on disk. A missing sidecar is treated as before, and one the app can't read changes nothing.
  - **Import** of a backup that `manifest.json` doesn't name now waits until an empty or malformed sidecar is 10 minutes old, because it may still be being written.
  - **After the upgrade** cron backups may change from Succeeded to Failed in History, all of them if your own script writes paths into the sidecars, and the backup status may show a component as failed or stale. Admins get the usual failure report for those that ended less than 48 hours ago. After a rollback to 1.19.0 the rows stay Failed, also once repaired.
  - See [A backup with an empty or malformed checksum sidecar](../backups.md#a-backup-with-an-empty-or-malformed-checksum-sidecar).


