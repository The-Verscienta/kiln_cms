# 0099. A pre-operation backup is held by a row and a token-owned `.keep`

- **Status** — accepted (2026-11-30).
- **References** — [#2228](https://github.com/The-Verscienta/kiln_cms/issues/2228)
  (part 2; owner decisions 2026-11-17, 2026-11-28 and 2026-11-29);
  [ADR 0098](0098-a-pre-migrate-backup-runs-beside-the-node-from-disk-only-and-is-pinned-by-keep.md)
  (the pre-migrate backup, which shares the `.keep` mechanism);
  [ADR 0062](0062-a-schedules-keep-holds-reach-backup-sh-through-a-third-presence-only-marker.md)
  (`.hold` markers);
  `KilnCMS.Backups.OperationHold`, `KilnCMS.Backups.Before.Holds`,
  `KilnCMS.Backups.Before.Keep`, `KilnCMS.Backups.Before.SetFiles`,
  `KilnCMS.Backups.OperationHoldKeepWorker`,
  `KilnCMS.Backups.OperationHoldSweepWorker`, `KilnCMS.Backups.Retention`.
- **Changelog** — the Unreleased section of [CHANGELOG.md](../../CHANGELOG.md),
  under Added ([long form](../changelog/unreleased.md#backup-operation-holds))
  and Upgrade notes
  ([long form](../changelog/unreleased.md#backup-keep-owners-upgrade)).

## The problem

Two editor operations destroy data that only a restore brings back: Empty
trash, and deleting a form that has submissions. The owner decided that each
takes a backup first, that a failed backup blocks it (with the operator
override `BACKUP_BEFORE_ALLOW_FAILURE`), and that the backup is exempt from
retention until the operation has succeeded. A failed operation's backup is
never released automatically: a platform admin releases it.

Retention deletes by age, keep counts and the newest slots. Nothing kept one
particular backup for as long as something outside the backup pipeline
needed it.

Nothing calls this yet. The holds ship at least one release before the
operations that use them. When each release is deployed in turn, the release
before those operations already reads the holds, both during that rolling
deploy and after rolling it back.

## Decision

A hold is **a row and a file**. The row (`backup_operation_holds`,
`OperationHold`) has the state, the Release button and the audit. The file is
`db/kiln-<stamp>.keep` on the set, holding a token only that hold has. It
keeps the set when the row can't.

### The row

**It is instance-wide**, like `backup_runs`. The `:backups` system actor
writes it, through named transitions:

| Status | Holds the set | Left by |
|---|---|---|
| `waiting` | no | `resolve` (to `ready`), `fail_backup` (to `backup_failed`) |
| `ready` | yes | `start_operation` (to `running`); `abandon` (to `abandoned`) while it has no token; the sweeper's `swept:claim` (to `operation_failed`) once it has one |
| `running` | yes | `succeed`, `fail_operation` |
| `operation_failed` | yes | `release`, a platform admin's alone; `succeed`, only after `swept:stuck` |
| `succeeded`, `backup_failed`, `abandoned`, `released` | no | nothing |

Every transition locks the row and judges it as locked
(`OperationHold.Changes.From`). A release that races a success, or a sweep
that races a claim, is decided by whichever gets the row first. There is no
destroy: a hold ends by a transition, so its history stays.

**The one write a person makes is `release`.** It records
`backup_hold_released` in the instance security log in its own transaction,
and an event that can't be written rolls the release back.

**One hold per stamp, ever.** `unique_stamp` covers ended holds too, so two
holds never share a `.keep`. Two requests that folded onto one backup give
one `ready` hold. The other becomes `backup_failed` (`set_taken`), and no
second backup is asked for.

**A status this release doesn't know still holds.** The column decides what
may be deleted, so the queries name the statuses that don't hold
(`docs/releasing.md`, "A column that decides what may be deleted"). What
became of that operation isn't known here, or whether it is running, so no
transition moves such a hold, `release` included. It stays until a release
that knows the status ends it. `operation` and `components` are
`KnownAtom` too. A component this release doesn't know never fails
retention's read of the holds, and never counts as verified or present.

### Retention reads it as a keep rule

`Policy.current/0` reads the holding stamps with the schedules. A read that
fails or is refused skips the pass, and leaves every `.hold` as it is: it is
never taken for "no holds". A held stamp's units are kept (`:pre_operation`,
part of rule 1) in every backup directory and on every destination, and take
no place in a keep count. Each gets a `.hold` while it has a data file, so
`backup.sh prune` keeps it too. The last look before each delete reads the
holds of that stamp again, and keeps the unit when they can't be read.

### Which run is the backup

The hold is opened first, and the backup asked for after it. It is the run of
the chain the request started. When the request queued or folded behind a
running backup, it is the first in-app run that starts after the hold, of a
chain other than the one it queued behind. A resume keeps its run's start, so
it is never taken for one. The run qualifies when it succeeded, every
component the hold asked for has a verified artifact, and its backup
directory is known. With `:reuse_minutes`, a recent qualifying run can be
held instead, if no hold ever had its stamp and a claim on this node wouldn't
refuse it.

### The `.keep`

`running` and `operation_failed` can last, so those holds also have a
`.keep`, unless the override let the operation start without one, or the
claim stopped before the file was made (`swept:claim`). It survives what the
row doesn't:

- **Restoring the held dump.** The dump is older than everything the row
  learned. A new backup's dump has the row as `waiting`, with no stamp and
  no token, which holds nothing. A reused backup's has no row at all. The
  set the operator just restored from keeps its `.keep`.
- **A rollback past this release.** The older release doesn't read the
  table, and its marker sync removes every `.hold` it didn't plan. Every
  release since recovery points existed keeps a `.keep`.
- **A `backup.sh` that predates `.hold`**, or a marker sync that is off or
  late.

`waiting` and an unclaimed `ready` have no `.keep`: nothing has been deleted
yet.

**One owner for life.** A Kiln-made `.keep` holds
`kiln-keep:v1:<type>:<32 hex digits>`, where the type is `hold` or
`pre-migrate`. It is never handed over. Retention and `backup.sh prune` only
test that a `.keep` exists, so its content and its mtime are free to use.

**The token is saved before the file exists, and written once**
(`KeepTokenOnce`). After a crash, a retry finds its own file by its content,
and two claims at once use the same token. The token is enough to delete the
file, so no person can read it, it is never in a job, a log or the page, and
`release` doesn't return it. The row records no inode or device: a remount
can change the device, and a reused inode proves nothing.

**The file appears whole, or not at all** (`Keep.publish/3`). A temporary
file in `db/` is written, synced, made `0600` and given the fixed mtime
`2000-01-01T00:00:00Z`, which is read back. It is then hard-linked into
place, so only one caller can create the `.keep`, and no reader sees half of
it. A link can be made and still be reported as failed, so the marker is
looked at before the answer is decided. A hold has no other way to make the
file. Where `BACKUP_DIR` has no hard links, or doesn't keep that mtime, the
claim is refused. An exclusive create could be seen empty, or be left empty by
a crash, and an empty `.keep` is how an operator makes one. Only a
pre-migrate boot falls back to it (ADR 0098).

**It is removed only while it is exactly that file**: a regular file holding
exactly the row's token, with the mtime it was made with (`Keep.remove/3`).
An operator who runs `touch` on it has adopted it, and it stays.

**An operator's file is never removed, and never counts for a claim.** Nor
does anything else but the hold's own file: each means `set_taken`. A hold
doesn't rely on a file it didn't make, because whoever made that file can
delete it. The hold's own file still counts after a `touch`, since its
content is the same.

### The claim

`claim/2` goes in this order, outside any transaction, and a retry does all
of it again:

1. **Save the token** on the row, and when the claim began.
2. **On the node that has the set's directory:** refuse when the pre-migrate
   status file names the stamp with any outcome but `succeeded`, or can't be
   read. Refuse unless the set's files are there. Create the `.keep`, or
   find the hold's own. Then check the file, the status file, the row and
   the set's files once more, in that order.
3. **When that isn't this node,** one job per attempt does step 2 there
   (`OperationHoldKeepWorker`, routed as the per-directory marker sync is).
   Only that job's own recorded success counts. The claim waits for it, 15
   minutes by default, and gets the failure it would have had here.
4. **Start the operation** (`start_operation`), from `ready` only. The
   operation runs only after that commits.

**"The files are there"** (`SetFiles`) means: every file the hold's own run
records for the components asked for is a regular file of its recorded size,
and the checksum sidecar is a regular file long enough for its lines. Files
are only looked at (`lstat`), never opened or hashed, so it takes no longer
for a large set. The check after the `.keep` is the one that counts, since
the `.keep` stops retention from deleting the set from then on. The one
before it only avoids making a file for a claim that can't succeed.

**A refusal after the file was made leaves the file.** Another attempt may
already have passed on it and be about to start the operation, and then the
file is what protects the set. It goes when the hold ends. If the hold
ended while the file was being made, that pin removes it, unless the status
file names the stamp or can't be read. If the row can't be read, the file
stays. A pin job that outlives its claim can still create the file for a
hold that is `ready`, `running` or `operation_failed`.

### When nobody finishes it

A sweeper (every 5 minutes) moves what nothing else will:

| What it finds | It becomes | Who can end it |
|---|---|---|
| `waiting`, its backup settled without a set, or 3 hours with nothing making it | `backup_failed` | already ended |
| `ready`, no token saved, for an hour | `abandoned` | already ended |
| `ready`, a token saved, an hour after its latest claim began | `operation_failed`, error `swept:claim` | a platform admin only |
| `running` for 24 hours | `operation_failed`, error `swept:stuck` | a platform admin, or the operation's own late success |

**`swept:claim` means the outcome is unknown.** The claim was interrupted or
refused and not retried, or a restore brought the row back from before its
operation ran. The row can't tell which, so it can't tell whether the
operation ran. The Backups page says "held (outcome unknown)". **An admin
must check whether the operation ran before releasing it.** A late success
doesn't end it: that row was never `running`, so no success can be its own.
The row refuses `swept:claim` for a hold that started its operation since
the sweeper read it.

**`swept:stuck` means nothing reported an end for 24 hours.** Usually the
node died. The operation may have finished, or may still be running, so an
admin checks that too. Anything that stops a hold after its operation may
have run leaves both the row and the file. `operation_failed` and unknown
statuses are never swept.

### The end

The transition that ends a hold (`succeed`, `abandon`, `release`) queues the
file's removal in its own transaction. If the job can't be queued, the hold
doesn't end. The job carries ids, not the token. It reads the row again and
deletes only for a `succeeded`, `abandoned` or `released` hold of that
directory.

**It reads the pre-migrate status file last, right before the delete**, and
leaves the file while the status names the stamp with any outcome but
`succeeded`, or can't be read. A boot can be using the set with no `.keep`
of its own (ADR 0098), and then the hold's file is the only `.keep` on what
that boot would restore. The removal tries again every 30 seconds for a day,
on any node until one with the directory takes it. After that it gives up
with a warning, and **the file stays until it is deleted by hand**. A file
left over only keeps a backup longer.

### What the override covers

`BACKUP_BEFORE_ALLOW_FAILURE`, naming the operation or `all`, covers:

- **A request refused outright** (no `pg_dump`, for example), when the hold
  is opened.
- **A `.keep` failure in a claim:** one that can't be made, `set_taken`, a
  set that isn't there or can't be looked at, the pre-migrate status file in
  the way, an unknown directory, no node with the directory taking the job,
  or a claim that waited too long. The operation starts with a warning and
  `allow_unpinned`. The row still holds.

It doesn't cover a hold that isn't `ready` any more, a hold or run that
can't be read, a token that can't be saved, or a pin job that ended without
saying why. Nor does anything here apply it to a backup that started and then
failed: that hold is `backup_failed`, and it can't be claimed.

## Rejected

- **A `Run.trigger` prefix as the hold.** It is free text, and nothing on a
  run says that the operation succeeded.
- **A new `Run.status` or `Run.origin` value.** It widens a column older
  releases read, and drops the run out of everything that counts succeeded
  runs.
- **`.hold` files as the record.** The marker sync removes any hold it
  didn't plan, so an older release drops them.
- **The `.keep` alone**, as for the pre-migrate backup. The editor flow
  needs a state an admin can see and release, with an audit event. A file
  can't say whether its operation succeeded.
- **The inode and device on the row**, as the pre-migrate status file first
  had. The exact token and mtime need neither.
- **An exclusive create when there are no hard links.** See above: it can be
  seen empty.
- **Counting an operator's `.keep` as the hold's.** The operator can delete
  it at any time, while the operation runs or after it has failed.
- **Sharing one backup between two holds.** The first to end would remove
  the other's `.keep`, or neither could.
- **Hashing the set at each claim.** It reads the whole set before every
  operation. `KilnCMS.Backups.Verify` does that when asked.
- **Removing the hold's file whatever the pre-migrate status says.** It may
  be all that keeps the set a failed migration is restored from.
- **Auto-expiring a failed operation's hold.** The owner said no.

## Consequences

- A held backup stays until someone releases it, however long that takes.
  The Backups page lists every hold that keeps a backup now.
- Every retention pass reads one more table. A failed read skips the pass
  loudly, as for the schedules.
- A claim that was refused and not retried also becomes "outcome unknown"
  an hour later, though its operation never ran: the token is saved first,
  and the row doesn't say why the claim stopped.
- Restoring the held dump leaves a `.keep` whose token no row has, so
  nothing removes it. It is deleted by hand once the set isn't needed. An
  empty Backups page doesn't prove that, because the restore took the hold
  off the page.

### Limits that remain

- **Check, then delete.** Reading a `.keep` and deleting it are two calls.
  One replaced or touched between them is still deleted. The gap is
  microseconds, and no portable call closes it.
- **A boot between its look and its write.** A boot looks at the `.keep`
  before it writes the status file, and the removal reads the status just
  before its delete. A removal in that gap can take a hold's `.keep` from
  the set the boot picked. The gap is short, since no dump comes between the
  two.
  The boot never counts on the file: it warns, and prints how to pin the
  set. Even unpinned, the set is never replaced by a dump.
- **Protected only while the status names that set.** Once a later boot
  records another set, reused or new, the hold's file can go when the hold
  ends, even if the first set is the one a failed migration would be
  restored from. An operator who needs that set pins it.
- **Clocks that differ between nodes.** Without a chain, a run's
  `started_at` is compared with the hold's `inserted_at`, and two nodes can
  have written them. A run that started just before the hold can be taken
  for its backup.
- **A filesystem that changes the fixed mtime later** (a copy or a remount
  that doesn't keep it) makes the file look adopted. It is never removed,
  so the set stays pinned longer than it needs to be.
- **A change that keeps the size isn't noticed.** `SetFiles` doesn't read
  the files. Nothing stops anyone but retention from deleting a set either.
- **A node that dies mid-create** can leave a `db/.kiln-keep.<hex>.tmp`.
  Nothing reads it or cleans it up, and it is harmless.

## When to revisit

When an operation can run longer than 24 hours, when a hold must cover a
backup the app didn't take, or when claims that were refused before their
operation could start need to end without an admin.
