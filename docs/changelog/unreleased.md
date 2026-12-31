# KilnCMS Unreleased — full release notes

The long-form entries behind the Unreleased section of
[CHANGELOG.md](../../CHANGELOG.md), as they were written when each change
merged. `CHANGELOG.md` carries the one-line summary of each; this file
carries the reasoning.

## Changed

<a id="touch-targets"></a>

- **Controls are larger on a touch screen.** Under `pointer: coarse`, the kit's buttons, tabs, pills, menu items and sidebar links, and all text fields and selects, are at least 2.75rem (44px) high. Buttons in the rich-text formatting toolbars are 2.25rem (36px), because fifteen of them share a row. Every other button, checkbox and radio is at least 1.75rem (28px). 44 and 28 are the default and minimum iOS control sizes in Apple's Human Interface Guidelines. On a phone, 26 of the editor's 45 controls were below 28px. Mouse layouts keep their sizes.
  - **Public pages too.** The rules are in the shared stylesheet, so public forms and buttons grow on phones as well. Your own custom CSS still wins; if it sizes these controls, check a page on a phone.

<a id="pressed-states"></a>

- **Controls show when they are pressed.** Kit controls get an inset wash of the text colour, and other buttons dim, as soon as they are pressed. Before, nothing changed until the server answered. Nothing moves, so Reduce Motion needs no exception.

<a id="increase-contrast"></a>

- **The system's Increase Contrast setting is honoured.** With `prefers-contrast: more`, secondary text is drawn at full strength, accents used as text move further from the surface, and borders are drawn as solid lines, in both themes. Before, the setting changed nothing.

## Fixed

<a id="console-muted-text"></a>

- **Secondary text in the console meets WCAG AA in the light theme.** Text at `text-base-content/60` measured 4.12:1 on white, `/50` 3.09:1, and the editor's "Insert" line 1.88:1, against a minimum of 4.5:1. All of it is now `/70`, at least 5.1:1, and so are the component kit's own secondary text and comments in highlighted code blocks. Decorative icons keep their lighter shade. The baseline that `muted_text_contrast_test.exs` ratchets against drops accordingly.

<a id="backup-malformed-sidecar"></a>

- **A cron backup beside a malformed checksum sidecar no longer counts as good (follow-up to #4099).** `scripts/restore.sh` refuses a dump, a single media archive or a set of parts when a line of its `.sha256` has a path or is blank, or when it doesn't list exactly the backup's files. The import of cron's backups only logged a warning, so History showed such a backup as Succeeded, it counted in the backup status, and retention could keep it as the last good backup while an older restorable one aged out. It now imports as Failed, "malformed checksum sidecar", also when `manifest.json` says the run succeeded.
  - **Already imported.** Judged again on the next import, and again after a repair, as for an empty sidecar in 1.19.0. The app reads each sidecar once after a restart, then only when it or the files beside it change. Only the status, error and log of imported rows change; backups the app made are not touched.
  - **Retention** keeps the older good backup until a newer good one exists, even once the refused one is repaired, and also the refused one, so a few more files may stay on disk. A missing sidecar is treated as before, and one the app can't read changes nothing.
  - **Import** of a backup that `manifest.json` doesn't name now waits until an empty or malformed sidecar is 10 minutes old, because it may still be being written.
  - **After the upgrade** cron backups may change from Succeeded to Failed in History, all of them if your own script writes paths into the sidecars, and the backup status may show a component as failed or stale. Admins get the usual failure report for those that ended less than 48 hours ago. After a rollback to 1.19.0 the rows stay Failed, also once repaired.
  - See [A backup with an empty or malformed checksum sidecar](../backups.md#a-backup-with-an-empty-or-malformed-checksum-sidecar).


