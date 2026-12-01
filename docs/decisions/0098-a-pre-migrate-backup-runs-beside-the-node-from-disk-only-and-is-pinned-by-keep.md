# 0098. A pre-migrate backup runs beside the node, from disk only, and is pinned by `.keep`

- **Status** — accepted (2026-11-28). Revised 2026-11-30, before any release
  shipped it: who owns each `.keep`, how one is made and removed, and that a
  picked set is never replaced by a dump
  ([ADR 0099](0099-a-pre-operation-backup-is-held-by-a-row-and-a-token-owned-keep.md)
  shares the mechanism).
- **References** — [#2228](https://github.com/The-Verscienta/kiln_cms/issues/2228)
  (owner decisions 2026-11-17 on the issue, and 2026-11-28);
  `KilnCMS.Backups.Before`, `KilnCMS.Backups.Before.Migrate`,
  `KilnCMS.Backups.Before.Keep`, `KilnCMS.Release.migrate/1`.
- **Changelog** — the Unreleased section of [CHANGELOG.md](../../CHANGELOG.md),
  under Upgrade notes, Breaking and Added
  ([long form](../changelog/unreleased.md#pre-migrate-backup)).

## The problem

Every boot runs `bin/migrate && bin/server`. A release whose migration goes
wrong (a data migration that rewrites rows badly, a column dropped too
early) changes the production database with nothing taken just before it.
The newest backup is whatever the schedule last took, up to a day old, and
what was written since is lost on a restore.

The owner decided that release migrations at deploy get a backup first, and
that a backup that fails **blocks** the deploy, with an operator override.

## Decision

`KilnCMS.Release.migrate/0` (what `bin/migrate` calls) backs the database up
before it migrates, when anything is pending, and pins the backup with a
`db/kiln-<stamp>.keep` marker while the migrations run.

**It runs beside the node, from disk only.** `bin/migrate` is a
`bin/kiln_cms eval`: only the Repo is started. There is no Oban, no backup
heartbeat and no serving node to ask, and the code is the new release's
while the schema is still the old one, so any Ash read of `backup_runs` or
the backup lock can fail on a table a pending migration changes. So the
backup is written the way `scripts/backup.sh db` writes one: `pg_dump
--format=custom`, checked with `pg_restore --list`, its `.sha256` sidecar,
and `manifest.json` with the trigger `pre-migrate`. No Ash, no resource
module and no Oban is reachable from it. A test walks the compiled call graph
to hold that. The Importer brings the set into History later, like a cron
backup.

**It dumps the database the migrator migrates.** Without
`BACKUP_DATABASE_URL`, the URL is `DATABASE_URL` when it names the Repo's
database, else the one rebuilt from the Repo's config. With it set (the
documented way for a Unix-socket Repo, or one whose connection `pg_dump`
can't use), the dump goes through it, but only after a check that it
reaches the Repo's database: `current_database()` and
`pg_postmaster_start_time()` (readable by any role), plus `system_identifier`
from `pg_control_system()` when the role may call it, read on the lock
connection and through `psql` with that URL and the same libpq environment
and password handling as `pg_dump`. When `system_identifier` is readable on
both sides, it and the name decide, and the start time is ignored: a
physical streaming replica shares its primary's identifier, and a dump from
it is a backup of the same database, so pointing `BACKUP_DATABASE_URL` at a
replica to spare the primary works. When either side can't read it, the
name and the start time decide, and a replica (which started at its own
time) is blocked with a message that says so and names the fix: `GRANT
pg_monitor` to the role, or the override. Any other mismatch blocks too,
naming the variable, never its value. Reuse (a) and (b) compare the
identities they recorded by the same rule. A backup of some other database would be the worst way to
be wrong before a migration. So with `BACKUP_DATABASE_URL` set, `psql` must
be installed too.

**One backup for servers booting together.** A Postgres advisory lock (key
`7739836656150734706`, the bytes of `kilnmigr`), taken on a connection of its
own with `pg_try_advisory_lock` polled once a second, serializes taking and
pinning the backup. It is released before the migrations run, which Ecto's
own migration lock serializes, so a server waiting for it never waits out a
long migration. It then finds the status file the first one wrote and
reuses that backup, or finds nothing pending. The wait is bounded by
`BACKUP_BEFORE_MIGRATE_TIMEOUT_MINUTES`, and a wait past it is a failure
like any other. The lock is also released in `after`, so a block's exit
releases it too.

**A failure blocks; only "not configured" skips.** `BACKUP_ENABLED=false` or
`BACKUP_BEFORE_MIGRATE=false` skips with a line saying so. Everything else is
a failure, and the boot exits 1 before any migration runs: a missing
`pg_dump` or `pg_restore`, no database URL, an unwritable `BACKUP_DIR`, a
free-space refusal, `pg_dump` or `pg_restore --list` failing, a lock or time
limit passed. `BACKUP_BEFORE_ALLOW_FAILURE=migrate` (or `all`) lets the
migrations run after a failure, with a warning. It still tries the backup
first. A value naming anything unknown is refused whole, so a typo
overrides nothing. While it is set, every boot says so and the security
posture check `core.pre_operation_backups` warns.

**The `.keep` lifecycle.** The marker is created only if none is there, so
one that was there already is never overwritten. It is never deleted either,
unless the status file a boot reuses records that this mechanism created it
and it is still that file, untouched (below). Every other reader of a `.keep`
only tests that it exists, so its content and its mtime are free to say whose
it is. After the migrations succeed, a marker this mechanism created is
deleted, but only while it is still that file, untouched. After a migration
raises, the marker stays: the backup is a recovery point until a later boot
of the same deploy migrates successfully, or an operator deletes the marker.
The status file `BACKUP_DIR/.kiln-pre-migrate.json` records the stamp, the
pending and applied versions, the database, the outcome (`running`,
`failed`, `succeeded`), when it was written, and whether the marker is this
mechanism's (`pinned_by_us`). If so, it also records the inode, device and
token (`keep`) and the mtime (`keep_mtime`).

**Each `.keep` has one owner, read from the file** (`Keep.owner/1`), never
only from its being there:

| What is there | Whose it is |
|---|---|
| `kiln-keep:v1:pre-migrate:<32 hex digits>`, with the fixed mtime | the boot that made it |
| `kiln-keep:v1:hold:<32 hex digits>`, with the fixed mtime | a backup hold (ADR 0099) |
| 32 bare hex digits, whatever the mtime | a pre-migrate boot, from before tokens named their owner |
| anything else that starts `kiln-keep:` | a version of Kiln this one doesn't know, never an operator |
| a whole `kiln-keep:v1` token with another mtime (`touch`) | an operator, who adopted it |
| anything else: empty, other text, or not a regular file | an operator |

**A marker this mechanism recorded is ours only while it is untouched**
(`Keep.ours?/3`). A named token must match exactly, with the recorded
`keep_mtime`, or the fixed mtime when none was recorded. The inode and device
play no part, since a remount can change the device. A bare token is judged
by its inode, device and content, as it always was, so the new rules never
delete a file that the old ones kept. A marker with any other kind of token,
a hold's included, is never ours.

**The marker appears whole.** It is written to a temporary file, synced,
made `0600`, given the fixed mtime (2000-01-01 UTC) and hard-linked into
place. Here a sync or an mtime that the filesystem refuses doesn't fail it:
the mtime the file really has is what `keep_mtime` records. When the link or
its temporary file can't be made, both a fresh dump and a reused set fall
back to **an exclusive create with the same token**. Whichever call made the
file, the boot knows it as its own, even when a link was made but reported as
failed. The exclusive create can be seen empty, or be left empty by a crash.
So without hard links, an empty `.keep` on a reused set counts as a marker
some boot may not have finished, not as an operator's. With hard links it is
an operator's `touch`.

**A marker that can't be made, or can't be read back, blocks the boot**, as
any failed backup does, and the override applies. Needing to read it back is
stricter than the first version, which only looked at the file. A marker the
boot can't identify is one that it, and every later boot, couldn't release.
The boot removes its own file first, if it can.

**A picked set is never replaced by a dump.** Once (a) or (b) below picks a
set, the boot uses it, or fails as it would over a fresh dump's marker. It
never dumps the database instead. A version is recorded only when its
migration has finished, and the advisory lock is released before the
migrations run. So the applied versions don't show that the database is as it
was when the set was made: a migration that isn't transactional can have
failed partway, or another server can be migrating now. A dump taken then is
no recovery point. With no set picked, the boot takes a fresh dump.

**On a picked set, only our own `.keep` or an operator's is relied on.** A
hold's, one from an unknown version of Kiln, one that can't be read, one that
keeps changing, or (without hard links) an empty one can go while the
migrations run. So can another boot's pre-migrate marker under (b), where
nothing says which boot made it. The set is used with no marker of ours
(`pinned_by_us: false`), and two warnings say why and print how to pin it.
Under (a), a pre-migrate marker that isn't, or is no longer, ours to delete
is used as an operator's is, as before. A fresh dump that finds a `.keep`
already there relies only on an operator's, an empty one included. It warns
about any other, or when the file has gone again.

- **For a hold's, the printed command is `touch`.** The new mtime makes it
  the operator's, so nothing of Kiln's deletes it. Its content stays, so a
  claim in progress still finds its own token.
- **For the rest, it is `echo keep >`.** The new content makes it the
  operator's. `touch` wouldn't change who owns a bare or unknown token, or
  an empty file without hard links. A file the app can't read needs its
  permissions fixed first: until it can be read, the app can't tell whose it
  is.

**Reuse instead of a second dump.** In order: (a) the stamp the status file
names, when its outcome is `running` or `failed`, it was written within the
timeout, of the same database, the pending set now is a non-empty subset of
the recorded one, and no version was applied that it didn't record. So a
restart loop or a migration that failed partway makes one backup, and the
status file keeps naming it, while a release rolled back for a week and
deployed again takes a fresh one. (b) The dump `manifest.json` names, when
the manifest is ok and the dump verified, on disk at its recorded size, and
finished (not stamped) within `BACKUP_BEFORE_MIGRATE_REUSE_MINUTES`; when
the manifest records its database (pre-migrate dumps do: name, server start
time, system identifier), it must be this one; and an earlier pre-migrate
set is reused only when the status file names it with exactly the migrations
pending now. With no status naming it, it isn't reused, and a fresh dump is
taken. A
manifest without a database (an in-app `bin/backup run --wait`, cron) dumped
`BACKUP_DATABASE_URL` or the Repo's URL, and the check above has already
held the first to this database. Taking `bin/backup run --wait` just before
a deploy therefore makes the boot reuse it. Nothing is re-hashed at boot.

**The free-space estimate** is the newest earlier dump's size
(`Preflight.dump_estimate/2`). Only when there is none is it the tables'
heap and TOAST (`sum(pg_table_size())` over tables and materialized views),
which leaves out the indexes a dump doesn't contain. It still overstates a
compressed dump, so on a first backup into an empty `BACKUP_DIR` it can
refuse one that would fit; `BACKUP_FREE_SPACE_CHECK=false` is the way past
it. `pg_database_size()` was rejected: it counts every index.

**A stamp is claimed like `backup.sh` claims one**: `mkdir .claims/<stamp>`,
stepping a second at a time past a stamp any file, work directory or claim
uses. A `pre-migrate` file inside marks the claim as this backup's, so a
claim older than the timeout that carries the mark (a boot killed mid-dump)
is swept with its `.partial`, and an unmarked one, which may be a running
`backup.sh`'s, never is. The `.partial` is touched every five minutes while
`pg_dump` writes, so the Importer never takes it for an interrupted run.

**A `BACKUP_DIR` on the root file system** (the same device as `/`) is backed
up and pinned anyway, with a loud warning: in a container that is the
image's own layer, which the next restart discards.

## Rejected

- **`Backups.request/2` and `await`, or `bin/backup run --wait` from
  `bin/migrate`.** There is no Oban or serving node under `eval`, and both
  read `Run` and `Lock` on the old schema.
- **Shipping `scripts/backup.sh` in the image.** It puts bash on the boot
  path, and its `db` command writes no manifest while `all` prunes.
- **A database row to hold the backup.** The table may not exist yet, and a
  restore erases it. The `.keep` marker is on disk and survives one.
- **Ignoring `BACKUP_DATABASE_URL` and always dumping the Repo's URL.**
  `pg_dump` can't use a Unix-socket Repo's rebuilt URL, and those
  deployments are told to set `BACKUP_DATABASE_URL`: every one of their
  deploys would be blocked.
- **A Postgrex connection for the identity check.** It would need a libpq
  URL turned into Postgrex options, TLS included; `psql` reads the URL
  exactly as `pg_dump` will.
- **Re-hashing a reused dump at boot.** It costs a full read of the dump on
  every deploy, for a file this release wrote and verified minutes earlier.
- **Treating "not configured" as a failure, or a blanket override.** The
  owner chose: only the two settings skip, and the override names
  operations.
- **An off-site copy at boot.** The backup stays in `BACKUP_DIR`.
- **Taking any `.keep` that is already there for an operator's.** This was
  the first version's rule. Once holds make markers too, it would rely on
  one that its hold removes while the migrations run.
- **Dumping the database when the picked set can't be pinned.** The new dump
  may be of a half-migrated database, and it would take the recovery
  point's place.
- **Blocking the boot on a `.keep` it can't rely on.** The set is there and
  usable. An operator can pin it with one command, and a hold can last for
  days.

## Consequences

- The first boot of this release takes a database backup, and boot time
  grows with the database's size. The healthcheck and Fly grace defaults are
  unchanged: an installation with a large database raises them, or takes
  `bin/backup run --wait` right before deploying so the boot reuses it.
- A deploy whose backup fails no longer boots. That is the point, and
  `BACKUP_BEFORE_ALLOW_FAILURE=migrate` is the way through for one deploy.
- On Fly or Render without a volume at `BACKUP_DIR`, the backup is lost at
  the next restart. The boot says so. The fix is a volume, or
  `BACKUP_BEFORE_MIGRATE=false`.
- A deployment with `BACKUP_DATABASE_URL` set needs `psql` in the image,
  and is blocked if the URL reaches another database. A replica is accepted
  when `pg_control_system()` is readable on both connections, and blocked
  when it isn't (`GRANT pg_monitor` fixes it).
- A boot that meets a hold's `.keep` migrates with a warning instead of a
  pin of its own. While the status file names the set with any outcome but
  `succeeded`, the hold's file isn't removed (ADR 0099). It can go in the
  short gap between the boot looking at it and writing the status, or after
  a later boot records another set, reused or new.
- On a filesystem that keeps another mtime than the fixed one, a marker
  `keep_mtime` doesn't record (a boot that died before writing the status)
  reads as an operator's. It is never removed, and another boot that reuses
  that set relies on it without a warning.
- `scripts/staging.sh` sets `BACKUP_BEFORE_MIGRATE=false` for its migrate:
  a staging clone is a copy already. It is an environment variable, not an
  option to `migrate/1`, so a release from before this change, which has
  only `migrate/0`, runs the same line.

## When to revisit

When the backup can run in the serving node before it serves (a boot phase
with Oban up and the schema checked), or when a replica must be accepted
without `pg_control_system()`.
