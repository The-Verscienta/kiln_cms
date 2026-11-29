# 0098. A pre-migrate backup runs beside the node, from disk only, and is pinned by `.keep`

- **Status** — accepted (2026-11-28).
- **References** — [#2228](https://github.com/The-Verscienta/kiln_cms/issues/2228)
  (owner decisions 2026-11-17 on the issue, and 2026-11-28);
  `KilnCMS.Backups.Before`, `KilnCMS.Backups.Before.Migrate`,
  `KilnCMS.Release.migrate/1`.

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

**The `.keep` lifecycle.** The marker is created exclusively, so one that was
there already is an operator's and is never deleted, unless the status file
a boot reuses records that this mechanism created it and it is still that
file: the same inode and device, and still holding the random token written
into it at creation (Linux reuses a freed inode number at once, so the inode
alone can't tell an operator's rewritten marker from ours; every other reader
of a `.keep` only tests that it exists). After the migrations succeed, a marker this mechanism created is
deleted, but only while it is still the same regular file. After a migration
raises, the marker stays: the backup is a recovery point until a later boot
of the same deploy migrates successfully, or an operator deletes the marker.
The status file `BACKUP_DIR/.kiln-pre-migrate.json` records the stamp, the
pending and applied versions, the database, the outcome (`running`,
`failed`, `succeeded`), when it was written, and whether the marker is this
mechanism's (with its inode, device and token).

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
set is reused only for exactly the pending migrations it was taken for. A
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
- `scripts/staging.sh` sets `BACKUP_BEFORE_MIGRATE=false` for its migrate:
  a staging clone is a copy already. It is an environment variable, not an
  option to `migrate/1`, so a release from before this change, which has
  only `migrate/0`, runs the same line.

## When to revisit

When the backup can run in the serving node before it serves (a boot phase
with Oban up and the schema checked), or when a replica must be accepted
without `pg_control_system()`.
