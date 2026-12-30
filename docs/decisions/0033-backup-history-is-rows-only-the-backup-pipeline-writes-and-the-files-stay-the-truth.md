# 0033. Backup history is rows only the backup pipeline writes, and the files stay the truth

- **Status** — accepted (2026-11-13), recording the choice that shipped with
  the backup history (#2217) in 1.9.0. The writers and the one write a person
  makes are described as they are today, after the step chain (#2218) and
  retention (#2219) added theirs. Partly superseded by
  [ADR 0072](0072-backup-presence-is-judged-per-artifact-off-the-page-and-expired-means-crons-prune-would-have-removed-it.md)
  (#2940, 2026-11-18): presence is judged per artifact, adds `:mixed`,
  `:probably_expired` and `:unknown`, and `:expired` follows cron's prune
  rules instead of an age heuristic; the disk is read off the page process.
  Amended 2026-11-26 by
  [#2846](https://github.com/The-Verscienta/kiln_cms/issues/2846): the
  importer may rewrite its own Interrupted row once, and the rewrites of a
  finished row are locked (see "Amendment").
  Amended 2026-12-24 by
  [#3448](https://github.com/The-Verscienta/kiln_cms/issues/3448): a
  re-send's write takes the same lock and merges (see the second
  "Amendment").
- **References** — [#2415](https://github.com/The-Verscienta/kiln_cms/issues/2415),
  [#2217](https://github.com/The-Verscienta/kiln_cms/issues/2217) and its pull
  request [#2414](https://github.com/The-Verscienta/kiln_cms/pull/2414);
  [#2218](https://github.com/The-Verscienta/kiln_cms/issues/2218) for
  `:cancel` and `:resume`, [#2219](https://github.com/The-Verscienta/kiln_cms/issues/2219)
  for retention, [#2554](https://github.com/The-Verscienta/kiln_cms/issues/2554)
  for the marker sync; the `Backups.Run` rows of the
  [policy matrix](../policy-matrix.md).
- **Changelog** — the 1.9.0 entry
  [Backups has a History](../changelog/v1.9.0.md#backup-history).

## The problem

`manifest.json` answers "what was the last backup". It is one object,
rewritten by whichever path ran last (`scripts/backup.sh` writes it only for
`all`), so it cannot answer "what happened every time", and it says nothing
about backups cron made before it. The Backups page needed a history of every
attempt, app-made and cron-made, and four questions decide whether that
history can be trusted:

- **Where does it live?** On disk next to the backups, or in the database.
- **Who may write it?** The pipeline, a platform admin, or both.
- **What is true when a row and the disk disagree?** A row says a file was
  written; an operator's `rm`, retention, or a restore onto another host
  changes the disk without telling it.
- **How do cron's backups get in?** `backup.sh` runs outside the application
  and has no database.

## Decision

- **A row per attempt, in Postgres, keyed by its stamp.**
  `KilnCMS.Backups.Run` (`backup_runs`) is instance-wide: no `multitenancy`
  block, and the read gate is `KilnCMS.Accounts.Checks.PlatformAdmin`, never
  `OrgAdmin`. The stamp (`YYYYMMDD-HHMMSS`, the one in the files' names) is the
  identity (`unique_stamp`). The chain opens a run (`:start`) before any file
  lands; a refused attempt is a `:skip` row and leaves `manifest.json` alone.
- **The pipeline's writes are the `:backups` system actor's alone.** One
  policy names `:start`, `:skip`, `:record_progress`, `:finish`, `:fail`,
  `:resume`, `:note_resume_refused`, `:import` and `:mark_pruned` and admits
  only `{KilnCMS.Checks.SystemActor, subsystem: :backups}`
  (`KilnCMS.Backups.system/0`); there is no `authorize_if PlatformAdmin` ahead
  of it and no `authorize?: false`. The writers today are:
  - the step chain, through `KilnCMS.Backups.Recorder`: opening, progress,
    finishing, failing (a chain whose node stopped included), skipping, and
    the chain's own `:resume` and `:note_resume_refused`;
  - `KilnCMS.Backups.Importer.run/0` (`:import`);
  - retention, which marks another run's deleted files through
    `KilnCMS.Backups.Recorder.mark_pruned/2` (`:mark_pruned`);
  - `KilnCMS.Backups.reconcile_stale_runs/1`, which fails a `running` run
    nothing has touched for longer than a step's timeout plus 15 minutes
    (`:fail`).

  Every Recorder write is best-effort: a refused or failed write logs a
  warning and never fails the backup.
- **People read, and make one write.** A platform admin reads the history
  (`:history` is theirs alone; the system actor's reads are narrowed to
  `:read`, `:running` and `:by_stamp`). The one write a person makes is
  `:cancel` (#2218): a platform admin stops a running backup. It has its own
  policy, the system actor is refused it, and it is recorded in the instance
  security log (`backup_canceled`). The **Resume** button writes no row: it
  requests a backup, and the chain's start step does the `:resume` as the
  system actor. There is no `destroy` action; the only delete is the staging
  scrub's (`KilnCMS.Staging.Scrub`, `backup_runs_purged`), which empties the
  table of a staging clone.
- **The files are the source of truth; the importer records what it finds.**
  The importer lists `db/` and `media/`, groups files by stamp and inserts one
  run per new stamp with an upsert whose `upsert_fields` are empty, so a row
  the application wrote, or an earlier import, is never modified.
  `manifest.json` only enriches a stamp whose files it names. The importer
  never reads a file's contents and never hashes or verifies one. An imported
  artifact is `verified: false` ("unverified (imported)") unless a covering
  `manifest.json` vouches for it, in which case the manifest's `verified` flag
  is copied as it stands. Its SHA-256, taken from `manifest.json` or else from
  a well-formed checksum sidecar, is recorded the same way, not checked against
  the file. It runs when a platform admin opens the Backups page, inside the chain
  (before the start step's `.partial` sweep, before retention prunes, and when
  a step fails), and in every marker sync.
- **`pruned` is stored; unexplained absence is computed on read.** Retention
  knows what it deleted, so it records it at the moment: the artifact's
  `local` destination becomes `pruned`. Everything else is worked out by
  `KilnCMS.Backups.Presence.for/2` when the page is shown, for the rows in
  view only, with an `lstat` per file: `:present`, `:pruned`,
  `:partly_pruned`, `:off_site_only`, `:expired` (a heuristic for imported
  runs past the retention window plus a day, since cron records no prune),
  `:missing` or `:none`. Nothing about presence is stored, so a restored file
  reads `on disk` again, and a run recorded by another node reads `missing` on
  a node whose `BACKUP_DIR` is its own.

## Rejected

- **Manifest-only history.** One object rewritten per run cannot hold a
  history, and growing it into a list would change a file cron also writes.
  The manifest stays as it was, for cron compatibility and for
  `KilnCMS.Backups.status/0`, and the history lives beside it.
- **A persisted `missing` flag.** Absence is relative to a host and a moment:
  `BACKUP_DIR` is host-local, and an `rm` or a restored file changes it
  without the application seeing. A stored flag would be wrong in both
  directions and need a sweep to keep it current. `pruned` is different
  because it records something the application did, when it did it.
- **Rows a platform admin can write.** The history is the record of what the
  pipeline did, and the rest of the pipeline now reads it
  (`KilnCMS.Backups.Retention`, #2219): retention never deletes the newest
  unit of each kind whose run succeeded with a verified artifact (for an
  imported run, a present one), and keeps a unit with no run until it ages
  out; the per-component status and its cron evidence read the runs too. A row a person could edit would let them change what
  retention deletes and what the alarm says. `:cancel` is the exception
  because it records a person's act, guarded and audited, and changes only a
  running backup's status.
- **An import cron.** In #2217 the importer was given no timer of its own: it
  runs where its result is read (the page) and where it matters (the
  pipeline), it is idempotent and bounded (one listing, one `select stamp`,
  one insert per new stamp), and a periodic job would add a job per node with
  nobody reading the result. Since #2554 the importer does run every 15
  minutes, as the first step of `KilnCMS.Backups.MarkerSyncWorker`'s sync,
  because that sync must classify cron's backups from their rows. It is still
  not a schedule of its own: with `KILN_BACKUP_MARKER_SYNC_CRON=false` the
  triggers are the page and the pipeline.

## When to revisit

- **Restore (#2226 and after) needs a person to mark a run**, for example as
  restored from. That is a new, named action with its own policy, as
  `:cancel` is, not a way into the pipeline's actions.
- **Rows can be deleted** (#2225): retention or an admin removing history
  needs its own action and decides whether a row outlives its files.
- **Imported runs get verified by Kiln itself** (#2225): today an imported
  `verified` only repeats what cron's manifest said. A verification that
  hashes files is a separate action that can set `verified`, never the import
  upsert, which must stay unable to modify a row.
- **A directory per host makes `missing` common.** Runs now carry the
  `dir_id` of their directory (#2539); presence could say "on another host"
  instead of `missing` once it reads it.

## Amendment (2026-11-26, #2846): an Interrupted import is rewritten once, under a row lock

"An earlier import is never modified" had one costly case. The importer
records a stamp with a `.partial` beside it, untouched for 3 hours, as a
failed run with the error "Interrupted: the backup stopped before it finished
and left .partial files behind" (#2478). An old `backup.sh` with no heartbeat,
or clocks that disagree badly, can get a live run recorded that way, and the
row then said Failed for a backup that had finished.

**The exception is narrow.** `Run`'s `:reevaluate_interrupted` action is the
`:backups` system actor's alone, in the same policy as the other pipeline
writes. It accepts only `status`, `error`, `components`, `finished_at` and
`artifacts`; the stamp, the origin, `started_at`, `keep_days` and the trigger
are never written, and the log keeps its entries and gains one line. The
importer finds the rows through the `:interrupted_imports` read (also the
system actor's alone; a platform admin is refused it) and calls the action
only when the stamp has no `.partial` left, every listed file is still
there, its newest file has settled, and every kind the row names is complete
(a covering manifest that succeeded, or a complete set with its sidecar). The
import upsert is unchanged: its `upsert_fields` are still empty, and it still
cannot modify a row.

**It happens once.** The action locks the row
(`get_and_lock_for_update()`) and `Run.Changes.ReevaluateInterrupted`
judges the row as locked: it must still be `origin: :imported`, `failed`,
with that exact Interrupted error, and carry no `pruned` mark on any artifact
or part under any key. Otherwise the write is refused with `StaleRecord` and
nothing changes. The rewritten row no longer carries the Interrupted error,
so a second importer on another node, or a later pass, is refused.

**`:mark_pruned` takes the same lock.** Retention used to read a run, compute
its new `artifacts` and send them; a re-evaluation committing between that
read and the write would have been overwritten with the old artifacts. Now
`:mark_pruned` takes `names`, `key` and `at` instead of `artifacts`, locks
the row, and `Run.Changes.MarkFiles` computes the marks from the row as
locked. Whichever of the two writes commits second sees the first one's
row: a mark is never lost to a re-evaluation, and a re-evaluation never
records files retention has marked deleted. The pattern is the one to reuse
for any later write to a finished row (a delete or a rescan, #2225): lock,
then compute from the locked row, never from the caller's struct.

**The accepted gap.** A row recorded with only `.partial` files has no
artifacts, so retention has nothing to mark on it. If retention deletes one
of the stamp's files after the importer stat'ed it and before the
re-evaluation takes the lock, the rewrite records that file as present
although it is gone. It needs a prune to land in the milliseconds between the
two. Presence is judged from the disk when the page is shown (see
"Decision"), so History does not show that file as on disk; only the stored
artifact is wrong.

**Mixed versions.** A node still on the previous release runs its own,
unlocked `:mark_pruned` and never re-evaluates. Nothing in the schema
changed, so a rolling deploy and a rollback are both safe; a row rewritten
before a rollback stays as rewritten.

## Amendment (2026-12-28, #4099): an empty checksum sidecar changes an imported row's verdict

`scripts/restore.sh` refuses a dump, a single archive or a part set beside a
0-byte `.sha256`, but the importer looked only at whether the sidecar was
there. It now records such a stamp as failed, "empty checksum sidecar", and
judges imported rows again on each pass, since most were recorded before this
and a sidecar can be emptied or repaired later.

`:reevaluate_interrupted` therefore takes two more moves, under the same lock
and policy and on `origin: :imported` rows only: `succeeded` to `failed` with
exactly that error, and back once the sidecar is repaired. Unlike the first,
they may happen more than once, and they may write only the status and the
error: a write that touches `components`, `finished_at` or `artifacts` is
refused, so no `pruned` mark can be lost. An Interrupted row whose set
finished beside an empty sidecar is re-evaluated as before, to `failed` with
this error, and can then be repaired like the others. The action keeps its
name, because a new one would need the same policy and the same guard.

Until the row is `succeeded` again, retention lets none of its units stand in
for an older good one, and keeps them beside it.

A repair is judged by the sidecar's form and names. Its checksums are not
compared with the data, which would mean reading a whole backup on an import, so
retention never lets such a run take the place of an older good backup: it goes
by the log line the repair leaves, and the next good backup takes the slot.

## Amendment (2026-12-29, #4099): so does a malformed one

`restore.sh` also refuses a sidecar with content: one with a line that isn't
`<64 hex>  <file name>` (a path, a blank line), or that doesn't list exactly the
backup's files. The importer only warned about those. They now fail the row the
same way, with an error of their own, "malformed checksum sidecar", and
everything in the amendment above holds for them: the moves
`:reevaluate_interrupted` allows, the repair, and what retention keeps.
`Checksum.judge_sidecar/4` is the one place that says what the script refuses,
and a test runs the script's own checks against it.

**An imported row is judged again without reading every sidecar on every pass.**
Emptiness shows in a `stat`; a malformed line doesn't. Each pass still stats the
sidecars of the imported rows, and reads one only when its inode, size, mtime or
ctime, or the names of the files beside it, changed since that node last read
it. What it read is kept in memory, so a restart costs one small read per
sidecar. A column on the row was the alternative. It would have needed a
migration and a write to every imported row, for something another node may see
differently.

**What can't be judged changes nothing.** A sidecar that is unreadable, not a
regular file or over 4 MB, or that changed while it was read, leaves the row as
it is, as a missing one does. Parts with a gap aren't compared with the
sidecar's list, because that is what a set looks like while it is being deleted.
A refused sidecar changed in the last 10 minutes waits, on a new stamp without a
covering manifest too: a checksum tool leaves it empty, then part-filled, while
it hashes.

**One repair writes the artifacts.** A sidecar can list a part the import
didn't find. When that part comes back, the row must know it, or a download and
a verification would go by an incomplete list. The repair may then record the
files anew, but only when every file of the row is among them and none is marked
`pruned`. A repair that lacks a file the row records is refused, so rewriting
the sidecar around a lost part doesn't make the backup good.

**Mixed versions.** 1.19.0 reads the new error as any failed run: it never
restores the row to `succeeded`, and its retention keeps such a run out of the
last good backup, but lets it be the newest complete one, as it did before.
Nothing in the schema changed.

## Amendment (2026-12-24, #3448): a re-send's outcomes are merged into the row, under the same lock

`:record_resend` (#2949) was the one write to a finished row that still sent
`artifacts` computed from a struct read earlier. A re-send works for as long
as its uploads take. Retention skips a backup with a work directory, but only
in its own `BACKUP_DIR`: a node with another directory that adopted this one,
or a pass that checked just before the re-send made its work directory, could
mark a file `pruned` meanwhile. The re-send's next write then put the old
artifacts back. History then showed a deleted copy as
present, and a restore or a delete would have trusted it.

**The write locks the row and merges.** The action keeps its guards (a
`succeeded` run, on the re-send's own chain), then locks the row, and
`Run.Changes.MergeResend` takes from the caller only what is newer than the
row as locked:

- Per file and destination key, the outcome with the newer `at` wins.
- A `pruned` mark gives way only to an `ok` whose upload began after it: a
  file sent again after its delete is there (ADR 0071). A later attempt that
  failed put nothing back, so the mark stays. On a tie, or when either entry
  has no `at`, the mark stays: `at` has a precision of one second.
- Keys and files only the row has stay. A re-send adds no files.
- `verified` only goes from true to false.
- A media set's parts are merged first, and the set's own entry follows from
  them: `pruned` once every part is, otherwise what the remaining parts add up
  to. A set with some parts marked is therefore not itself marked, as
  `:mark_pruned` leaves it. Presence, Verify and downloads judge the parts;
  History's destination chips show the set's own entry.

**An outcome's `at` is when that file's upload began**, not when the pass over
all files ended. A pass can take hours, and an `ok` stamped at its end would
have been newer than a mark made in the middle of it. A file skipped because
an earlier attempt sent it keeps that attempt's outcome and time.

**`state.json` may lack a mark.** A step writes it before the Run (#2538), so
the next step starts from artifacts without it. The merge at each write is
what keeps the mark, not the state a step carries.

**Accepted gaps.**

- A file retention deletes between two attempts of one step is not sent
  again: `state.json` lists it as sent. The file is shown as pruned, while
  the destination's own entry on the run counts it as reached.
- Retention marks what it deleted when its pass ends. A file it deleted, that
  was then sent again before the pass ended, stays marked although the copy
  is there. So does one deleted while its new upload was already running.
  That errs on the safe side.
- The two times can come from different nodes. If the clock of the node that
  ran retention is behind by more than the time between the upload and the
  delete, its mark looks older than the upload and is replaced. Likewise a
  re-send's `ok` stamped earlier than the failure it follows, by a clock
  that is behind, leaves the file shown as failed; the destination's own
  entry says it was reached.

**Mixed versions.** Nothing in the schema changed, so a rolling deploy and a
rollback are both safe. A re-send that runs on a node of the previous release
still writes its artifacts whole until that node is replaced.
