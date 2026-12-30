# Backups from the command line

`bin/backup` is the backup command line of a release. It lists the backups
in History, starts one, re-checks a backup's files, checks a backup before a
restore, reports what retention would delete, and imports the backups cron
made. It does from a shell what
the Backups page does in the browser, with output a script can read
(`--json`) and an exit status it can act on. In a checkout the same commands
are `mix kiln.backup.list`, `mix kiln.backup.run` and so on.

What backups are, where they live and how retention decides are in
[Backups & restore](backups.md). This guide covers the commands only.

It has no `restore` and no `unlock` yet (those are tracked in #2226 and
#2239): `preflight` checks a backup before a restore and restores nothing, and
restoring is still `scripts/restore.sh` on the host (see
[What it does not do yet](#what-it-does-not-do-yet)).

## The commands

| Command | What it does | Runs |
|---|---|---|
| `bin/backup list [--limit N] [--json]` | The newest backups in History (default 20, at most 100), whether each one's files are on this host's disk, and what is running now. | beside the node |
| `bin/backup run [--components db,media] [--wait [--timeout SECONDS]] [--json]` | Asks for a backup now, as the Backups page's button does, with the trigger `console`. `--wait` follows it to its end. | inside the node |
| `bin/backup verify <stamp or id> [--identity-file PATH] [--json]` | Re-checks one backup's files on this host, and decrypts an encrypted one in memory with a key. Records nothing. | beside the node |
| `bin/backup preflight <stamp\|id> [--components db,media] [--identity-file PATH] [--json]` | Checks one backup in this backup directory, and facts about the app's database, before a restore with `scripts/restore.sh`. Restores nothing, and is designed not to change anything. | beside the node |
| `bin/backup prune [--dry-run] [--json]` | Reports what retention would delete here and on each destination whose pruning is on, and each destination's pruning state. Deletes nothing. `--dry-run` is accepted and changes nothing, since every `prune` is a dry run. | inside the node |
| `bin/backup rescan [--destinations] [--json]` | Imports the backups cron made in this host's backup directory into History. With `--destinations`, also looks on every backup destination for backups that aren't in History, and adds them. | inside the node |
| `bin/backup help` | Prints the usage. So do `--help` and `-h`, on their own or after a command. | beside the node |

Flags go **after** the command. `bin/backup --json list` is a usage error
(exit 2); `bin/backup list --json` is right. The one exception is
`bin/backup --help`.

`verify` and `preflight` take a backup's stamp (`YYYYMMDD-HHMMSS`, as
History and the file names show it) or its run id (a UUID, the `id` that
`list --json` prints). Anything else is a usage error, and nothing is read.

`--components` names `db`, `media`, or both, each once (`db,media`). Without
it, `run` backs up everything this deployment backs up, and `preflight`
checks every component the backup has.

## Where each command runs

`bin/backup` hands each command to the release's own `bin/kiln_cms`, in one of
two ways:

- **Beside the node** (`list`, `verify`, `preflight`, `help`):
  `bin/kiln_cms eval` starts a second, short-lived Erlang VM that starts only
  the database connection. It works while the application is stopped, as
  long as the database is up; `preflight` also checks a stamp's files when
  the database is down. `verify` and `preflight` must run here: they hash
  every file of a backup, which can be gigabytes, and that work stays off the
  VM serving your sites. Sent to the serving node, either is refused with
  exit 2 and the code `runs_beside_node`, before any work.
- **Inside the node** (`run`, `rescan`, `prune`): `bin/kiln_cms rpc` runs the
  command in the serving application. These need what only that VM has: its
  job queue for the backup's steps, and the importer state that `rescan`
  resets. They fail when the application is not running. Started beside the
  node, they are refused before anything is started, with exit 1 and the
  code `needs_running_node`.

Under `rpc`, a command's own output comes back to your terminal, but the
application's log lines (for example "Backup retention skipped: …") go to the
server's log, as every other log line of the running app does. Under `eval`
in a release, log lines go to stderr, so `--json` output on stdout stays one
clean JSON object. `preflight`'s VM logs nothing at all: its output is the
command's alone.

What you type never becomes part of an Elixir expression. `bin/backup` joins
its arguments with newlines and base64-encodes them, and the release decodes
them as plain strings. An argument that holds a line break is refused with
exit 2 before anything runs.

## Exit codes

| Code | Meaning |
|---|---|
| `0` | The command did what it was asked. |
| `1` | The command ran and failed, or couldn't run (the database unreachable, a backup that failed, a file that doesn't match). |
| `2` | A usage error: an unknown command or flag, a bad value, a misplaced flag. Nothing ran. |

When the application isn't running, `run`, `rescan` and `prune` never reach
the command line's code: `bin/kiln_cms rpc` prints its own error and exits
non-zero, with no JSON.

`run` without `--wait` exits `0` when the request was accepted, including when
the backup was queued behind a running one. It doesn't say whether the backup
later succeeds; `--wait` does.

`preflight` exits `0` only in the case its own output spells out:

> Exit 0 and JSON "ok" mean only that the checks finished and the backup section is neither blocked nor incomplete. They don't mean that a restore will work, and the runbook and in-app sections never change them.

It exits `1` for everything else, including a good backup checked without a
database, and `2` for a usage error. See
[Check a backup before a restore](#check-a-backup-before-a-restore).

## List the backups

1. On the server, in the release directory (in Docker, see
   [Run it in Docker](#run-it-in-docker)), run:

   ```bash
   bin/backup list --limit 5
   ```

2. You see one line per backup, newest first: stamp, status, origin (`app`
   for an in-app backup, `imported` for one cron made), components, whether
   its files are here, and its size. A backup running now has its own line
   at the top and `(running now)` on its row.

   ```text
   20261126-031700  succeeded app      db,media present          1.2 GiB
   20261125-031700  succeeded imported db       present          48.3 MiB
   20261119-031700  succeeded app      db,media pruned           1.1 GiB
   ```

The presence column reads the backup directory the way the History page does:
`present`, `partly_pruned`, `pruned` (this app's retention removed it),
`off_site_only`, `expired` or `probably_expired` (cron's prune removed it),
`missing` (gone for no recorded reason, or recorded on another node), `unknown`
(the directory or a file couldn't be read), `mixed` (the backup's components
differ; `--json` has each one) or `none` (the backup produced no files).

## Start a backup and wait for it

1. Run:

   ```bash
   bin/backup run --components db --wait
   ```

2. You see `Backup started (chain 5f0c7c1e-…).` at once. The backup runs in
   the application's job queue, exactly as one started from the Backups page.
   History shows it with the trigger `console`.
3. When it ends you see `Backup succeeded (20261126-101500).` and the
   command exits `0`. A backup that fails, is canceled or is skipped exits
   `1` with an `error:` line that says which.

Without `--wait`, the command returns once the backup is requested, and
`bin/backup list` shows how it goes.

**Stopping the wait doesn't stop the backup.** Ctrl-C, a closed SSH session
or `--timeout` ends the waiting only; the backup carries on in its chain. To
stop the backup itself, cancel it from the Backups page
([Cancel a running backup](backups.md#cancel-a-running-backup)). Under `rpc`
the serving node notices that the caller left within about ten seconds and
stops following the backup.

**`--timeout SECONDS`** bounds the wait: 3 hours by default, 1 to 86400
seconds (24 hours). It applies only with `--wait`; on its own it is a usage
error. Reaching it exits `1` with the code `timeout`: "stopped waiting at
--timeout; the backup carries on (bin/backup list shows it)".

**`--wait` follows only a backup this request started.** When another backup
is running, the request is still made, but there is nothing of its own to
follow yet:

- **queued**: the request is queued behind the running backup and starts when
  that one ends. With `--wait` the command exits `1` with the code `queued` at
  once; the queued backup still runs. Run `bin/backup run --wait` again
  after the running one ends, or leave out `--wait`.
- **folded**: a backup of the same kind is already queued behind the running
  one, and it covers this request. With `--wait` the command exits `1` with
  the code `not_started`; follow it with `bin/backup list`.

Without `--wait`, both exit `0` and print what happened. A request refused
outright (another kind of backup already queued, backups turned off, no
`pg_dump`) exits `1`; the codes are under
[What can go wrong](#what-can-go-wrong).

## Verify a backup

1. Find the backup's stamp with `bin/backup list`.
2. Run, with that stamp:

   ```bash
   bin/backup verify 20261126-031700
   ```

3. You see one line per check, then the verdict. Exit `0` means every file
   that is here matched:

   ```text
   Backup 20261126-031700:
     ok      sha256     kiln-db-20261126-031700.dump: matches the digest the backup recorded
     ok      sidecar    kiln-db-20261126-031700.sha256: lists the recorded digests
     ok      pg_restore kiln-db-20261126-031700.dump: pg_restore --list reads it
     ok      sha256     kiln-media-20261126-031700.tar.gz: matches the digest the backup recorded
     ok      sidecar    kiln-media-20261126-031700.sha256: lists the recorded digests
   Backup 20261126-031700 verified here (2 file(s) hashed).
   ```

For each file of each component, in this order, it checks:

1. **Its name.** Every file name in History must be a file of this backup's
   stamp and component, not a `.partial`, with part numbers in order. A name
   that isn't fails as `unsafe_name`, and no path is built from it.
2. **That it is here**, as a regular file (a symlink fails as
   `not_regular`). A file that is gone is skipped, not failed, when History
   says why: this app's retention pruned it, a copy reached an off-site
   destination (it is never fetched back to check), or cron's prune removed
   it, judged as the History page judges it. Otherwise it fails as
   `missing`.
3. **Its SHA-256 and size** against what the backup recorded (`changed`
   when they differ), and for a media set whose every part is here, the
   set's own digest. A backup with no recorded digest (a cron backup imported
   without one) is checked against its sidecar's digest instead, without a
   size; with neither, the file fails as `no_digest`.
4. **The sidecar** (`kiln-<component>-<stamp>.sha256`) against the recorded
   digests: `sidecar_missing`, `sidecar_changed` or `sidecar_malformed` when
   it isn't right.
5. **A dump whose digest matched** is listed with `pg_restore --list`, so its
   table of contents still reads. A missing `pg_restore` is a failure
   (`pg_restore_missing`), never a pass. Media archives are checked by
   digest; they aren't listed.

### An encrypted backup

An encrypted file (`.age`, written when backup encryption is on; see
[Encrypted backup files](backups.md#encrypted-backup-files))
has its digest, size and sidecar checked the same way, since they are of the
encrypted bytes. What else is checked depends on whether there is a key.

**Without a key,** an encrypted dump isn't listed. Its `pg_restore` line
reads

```text
  skipped pg_restore kiln-db-20261126-031700.dump.age: encrypted: listing needs the key, so the dump's table of contents was not listed; pass --identity-file <key file> to decrypt it
```

A skipped check fails nothing: the backup still verifies when its digest
and sidecar match. In `--json` it is `"result": "skipped"`, `"code":
"encrypted"`.

**With a key,** each encrypted file whose digest matched is decrypted, and a
dump is then listed. The key is, in this order:

1. `--identity-file PATH`: the absolute path of an age post-quantum key file
   (`AGE-SECRET-KEY-PQ-1…`, as `age-keygen -pq` writes it). A relative path
   is a usage error. A file that can't be read exits `1` with the code
   `identity_file_unreadable`, and one that doesn't hold exactly one such key
   with `identity_file_invalid`; nothing is checked, and the file's content
   is never printed.
2. Else, when this node runs in key mode (`BACKUP_ENCRYPTION_KEY` or
   `BACKUP_ENCRYPTION_KEY_FILE` is set), that key. If it can't be read now,
   each encrypted file's `decrypt` check fails with the code
   `key_unreadable`, and the backup is not verified.

For example:

```bash
bin/backup verify 20261126-031700 --identity-file /root/kiln-backup-key.txt
```

```text
  ok      sha256     kiln-db-20261126-031700.dump.age: matches the digest the backup recorded
  ok      sidecar    kiln-db-20261126-031700.sha256: lists the recorded digests
  ok      decrypt    kiln-db-20261126-031700.dump.age: decrypts with the key (3f1c0a9e5b7d2c44): every chunk authenticated
  ok      pg_restore kiln-db-20261126-031700.dump.age: pg_restore --list reads the decrypted dump
```

1. **`decrypt`**: the whole file is decrypted into nothing first, so every
   chunk is authenticated, the last one included. Listing reads only the
   start of a dump, which proves nothing about the rest. When it fails, the
   code says why:

   | Code | Meaning |
   |---|---|
   | `wrong_key` | The file isn't encrypted to this key. The detail names the keys it needs, by the first 16 hex characters of their key ids; `--json` has the full ids in `key_ids`. |
   | `header_damaged` | The backup recorded this key, but the file's header doesn't open with it: the header is damaged. |
   | `wrong_key_or_damaged` | The file doesn't open with this key, and the backup recorded no key ids to tell a wrong key from a damaged header. |
   | `damaged` | The header opened, but the content is damaged or truncated. |
   | `unreadable` | The file couldn't be read. |
   | `no_ml_kem` | This node's crypto library has no ML-KEM-768 (it needs OTP built against OpenSSL 3.5 or later), so nothing was decrypted. Run it where it has. |
   | `key_unreadable` | The configured key couldn't be read now. Pass `--identity-file`. |

   A key was asked for, so a `decrypt` check that couldn't run fails like
   any other: the backup is not verified, and the command exits `1`.

2. **`pg_restore`**, for a dump that decrypted: its plaintext is streamed
   into `pg_restore --list`'s standard input, with the same output limits
   as `preflight`'s listing (32 MiB and 500,000 lines; `pg_restore_stopped`
   past them). It has no time limit of its own: the command's 24 hours
   bound it. When the listing fails, `pg_restore`'s
   output isn't shown, since it would be the backup's. A dump that stops
   decrypting part way through the listing changed after it was checked
   (`decrypt_changed`): the listing decrypts the file a second time, after
   the full pass.

Media parts get the `decrypt` check only: they aren't listed.

**The plaintext never touches the disk.** It exists only in the command's
memory and on its way into `pg_restore`, whose file size limit is 0. When
`verify` decrypts (a key file was given, or key mode is needed for an
encrypted backup), it gets `preflight`'s protections: Erlang's crash file is
turned off before the key is read (`crash_files_on` when that fails, and
nothing is read), the work runs in a process that logs nothing and stops
after 24 hours (`deadline`) or on an unexpected error (`internal`, whose
text is dropped), and `bin/backup` turns off core files for every `verify`
(see [Remaining risks](#remaining-risks)). `mix kiln.backup.verify` doesn't
turn off core files.

A backup is verified only when at least one file was hashed and nothing
failed. When every file was skipped (all pruned, or off-site only), the
command exits `1` with the code `nothing_local`: there was nothing here to
check, which is not a pass.

**It records nothing.** `verify` writes no History field, no marker and no
sidecar. In particular it never sets a backup's **verified** flag: only the
backup that wrote a file vouches for it
([ADR 0033](decisions/0033-backup-history-is-rows-only-the-backup-pipeline-writes-and-the-files-stay-the-truth.md)).
`list` keeps showing what the backup recorded, and `verify --json` reports it
per component as `recorded_verified`, next to what it found now.

**A backup that is still being written isn't checked.** One whose status is
running, or whose stamp the backup lock holds, exits `1` with the code
`in_progress`. When the lock can't be read, whether the backup is still being
written can't be told either, so `verify` checks nothing and exits `1` with
the code `lock_unreadable`; try again.

**Run it on the node that holds the files.** The backup directory is
per host. When a backup was recorded on another node, its files are reported
`missing` with "this run's files are in another node's backup directory",
and `--json` has `dir_id_mismatch: true`. When this host's directory id
can't be read, `dir_id_error` says so, and a missing file's detail says that
it can't be told whether the backup was recorded on another node.

**When the database is down,** `verify` can't read History and exits `1`
with the code `database_unreachable`. Use `scripts/backup.sh verify` on the
host instead: it needs no database. It checks the newest backup only, and it
is more lenient than `bin/backup verify`: a backup with no sidecar passes it
with "structure checked only", while `bin/backup verify` fails a missing
sidecar (`sidecar_missing`) and a file with nothing to check it against
(`no_digest`).

## Check a backup before a restore

`bin/backup preflight` checks one backup in this backup directory before you
restore it with `scripts/restore.sh`, and reads some facts about the app's
database. It restores nothing, and it is designed not to change anything:
every database read is in a read-only transaction that is always rolled back,
files are only listed, `lstat`ed and read, and it starts no job, takes no lock
and contacts no backup destination. Kiln still has no in-app restore. Part
of #2226.

You start on the server, in the release directory (in Docker, see
[Run it in Docker](#run-it-in-docker)), with the backup's files in
`BACKUP_DIR`: its dump in `db/` and its media set in `media/`, each beside its
`.sha256` sidecar.

1. Find the backup's stamp with `bin/backup list`, or from its file names
   (`kiln-db-<stamp>.dump`). A backup with no row in History, such as the
   backup taken before a release's migrations, is found by its stamp too.
2. Run, with that stamp:

   ```bash
   bin/backup preflight 20261118-031700
   ```

   To check only the database or only the media, name it:

   ```bash
   bin/backup preflight 20261118-031700 --components db
   bin/backup preflight 20261118-031700 --components media
   ```

3. You see the backup's stamp and where the expected checksums came from,
   then three sections of checks, the facts it read, and what the exit code
   means. For a backup whose run succeeded, checked with the database up:

   ```text
   Preflight of backup 20261118-031700, in this backup directory. It restores nothing and is designed not to change anything.
   From its run (succeeded). Checked: db against the run's checksums, media against the run's checksums.

   Backup: no blockers found
     ok      set                 db: the backup's files were identified
     ok      set                 media: the backup's files were identified
     ok      sha256              kiln-db-20261118-031700.dump: matches the expected checksum
     ok      sidecar             kiln-db-20261118-031700.sha256: the sidecar lists the recorded checksums
     ok      pg_restore          kiln-db-20261118-031700.dump: pg_restore lists the archive
     ok      sha256              kiln-media-20261118-031700.part01.tar.gz: matches the expected checksum
     ok      sha256              kiln-media-20261118-031700.part02.tar.gz: matches the expected checksum
     ok      set_sha256          media: matches the expected checksum
     ok      sidecar             kiln-media-20261118-031700.sha256: the sidecar lists the recorded checksums
     ok      file_changes        no change was seen between the first and last read; this isn't atomic and can become out of date
     ok      run_record          the backup's run was read
     ok      run_status          the run succeeded
     ok      directory           the run doesn't name another backup directory
     ok      in_progress         the backup lock doesn't hold this backup
     ok      archive_format      db: the archive is in custom format
     ok      archive_migrations  db: the archive's migration versions were read

   Runbook (scripts/restore.sh): incomplete
     ok      pg_restore_tool     db: pg_restore was found
     unknown client_server_pair  db: whether this pg_restore and the server it restores to work together isn't proved
     ok      checksum_tool       a SHA-256 tool was found
     ok      tar                 media: tar was found
     unknown target              where restore.sh would restore to isn't checked
     unknown secret_key          db: not checked. Restore with the SECRET_KEY_BASE the backup was taken under: without it, the keys stored in the database can't be decrypted. Keep it with your backups

   In-app restore: not available in this release (blocked)
     ok      migrations_newer    db: the dump has no migration newer than this release's newest
     ok      migrations_unknown  db: every other migration in the dump is one this release has
     ok      migrations_pending  db: migrations of this release that the dump doesn't have (0)
     ok      migrations_live     db: the live database has the same migrations as the dump
     ok      server_version      db: the app's server isn't older than the one the dump came from
     unknown client_server_pair  db: whether this pg_restore and the server it restores to work together isn't proved
     unknown extensions          db: the app's server offers the extensions the dump needs; the right to create them isn't proved (citext)
     ok      role_createdb       db: the app's database role has this right
     ok      role_owner          db: the app's database role has this right
     ok      replica             db: the app's database isn't a replica
     ok      media_storage       media: this site's media storage, as a fact; it says nothing about the archive
     block   availability        in-app restore isn't available in this release; use scripts/restore.sh

   Facts
     pg_restore major version     17
     dump's server major version  17
     dump's extensions            citext
     app's server                 major 17, version 170006
     app's database encoding      collate C.UTF-8, ctype C.UTF-8, encoding UTF8
     app's database bytes         734003200
     extensions installed         citext, pg_trgm, plpgsql, vector
     migrations applied           298
     free bytes here              52613349376
     media storage                local, one_root

   5 unknown. An unknown check wasn't passed.
   Exit 0 and JSON "ok" mean only that the checks finished and the backup section is neither blocked nor incomplete. They don't mean that a restore will work, and the runbook and in-app sections never change them.
   ```

4. Read the **Backup** section first. `no blockers found` there, with the
   command's exit `0`, means the files are the ones the backup recorded and
   the dump's table of contents reads. Then read **Runbook** for what
   `restore.sh` needs on this host. When you are ready, restore with
   `scripts/restore.sh`, as the restore runbook in
   [Backups & restore](backups.md) describes. Decide first which admin
   keeps their access: `restore.sh db` refuses to start without
   `RESTORE_KEEP_ADMIN=<an admin's email>`, and holds every other staff
   account until that admin approves it, or `RESTORE_KEEP_ACCOUNTS=1` for a
   routine restore that holds nobody
   ([who is held](backups.md#what-a-database-restore-ends-and-what-it-does-not)).
   Preflight checks neither.

A hash of a whole backup can take a while. Everything stops at 3 hours (the
code `deadline`).

### What the sections mean

Each check sits in one of three sections, and each section adds up to one
result.

| Section | What it covers |
|---|---|
| **Backup** | The files: that the set is complete and not still being written, each file's SHA-256 and size, the sidecar, the run's record and status, whether a file changed while it was checked, and the dump's format and migration versions. It is the only section that says anything about the backup itself, and the only one the exit code reads. |
| **Runbook** (`scripts/restore.sh`) | What `restore.sh` needs on this host: `pg_restore` for a dump, a SHA-256 tool, and `tar` for media. It also always says that where `restore.sh` would restore to isn't checked, and, for a dump, that `SECRET_KEY_BASE` isn't checked. It doesn't look for `psql` or `createdb`, which `restore.sh db` also runs, and doesn't check the `psql` 15 or later that `RESTORE_KEEP_ADMIN` needs ([system-requirements.md](system-requirements.md#running-the-backup-scripts-on-the-host)). `restore.sh` refuses an older `psql` itself, before it changes anything. |
| **In-app restore** | What restoring in the app would need: the dump's migrations against this release's and the live database's, the server's version, extensions, the app role's rights, and whether the database is a replica. In-app restore isn't available in this release, so this section is always `blocked`. |

No check about the server, its version, role or extensions, or this site's
media storage, is in the Backup section, so the other two sections never make
a good backup look bad, and never change the exit code.

| Result | Meaning |
|---|---|
| `blocked` | At least one check in the section is `block`. |
| `incomplete` | Nothing blocks, but at least one check is `unknown`, or the section has no checks. |
| `no_blockers_found` | Every check made is `ok` or `warn`. Text output writes it as `no blockers found`. It doesn't mean that a restore will work. |

No value says "ready", "safe" or "compatible", because nothing was restored.

Each check is `ok`, `warn`, `block` or `unknown`. **An unknown check wasn't
passed**: it means the check couldn't be made, and it never counts as `ok`.
The report counts them (`unknown_count`). Some checks are always unknown,
because nothing short of a restore could answer them:

- whether this `pg_restore` and the server it restores to work together
  (`pair_not_proved`, in Runbook and In-app restore);
- where `restore.sh` would restore to (`target_not_checked`, in Runbook);
- for a dump, the key (`secret_key`, in Runbook): "not checked. Restore with
  the SECRET_KEY_BASE the backup was taken under: without it, the keys
  stored in the database can't be decrypted. Keep it with your backups".

So Runbook is never better than `incomplete`, and In-app restore is always
`blocked`. Neither changes the exit code.

### What exit 0 means

> Exit 0 and JSON "ok" mean only that the checks finished and the backup section is neither blocked nor incomplete. They don't mean that a restore will work, and the runbook and in-app sections never change them.

That sentence is `KilnCMS.Backups.Restore.Report.exit_meaning/0`. The help,
the text output and the JSON's `exit_meaning` all print it.

| Exit | When |
|---|---|
| `0` | The checks finished and the Backup section is `no_blockers_found`. |
| `1` | Anything else: the Backup section is `blocked` or `incomplete`, the checks didn't finish (the run or the database couldn't be read), or there is no report at all (an `error` code, under [What can go wrong](#what-can-go-wrong)). |
| `2` | A usage error. Nothing was read. |

### Where the expected checksums come from

The first lines name the source:

- **`From its run (succeeded).`** The backup has a row in History. Each file
  is checked against the checksums the run recorded, and its sidecar against
  them too. The files never override the run: a data file of this stamp that
  the run doesn't list blocks that component (`run_and_files_disagree`).
- **`From its files; no run was used.`** No run is recorded for the stamp,
  which is normal for a backup taken before a release's migrations, or the
  run couldn't be read. The files are checked against their `.sha256`
  sidecar only. A sidecar sits beside its files, so a match shows only that
  they haven't changed since the sidecar was written. `manifest.json` is
  never read.

A run's stored **verified** flag is history only. The JSON shows it as
`set.run.recorded_verified`, and no check reads it: a stored `true` doesn't
hide a changed file, and a stored `false` doesn't block a good one. A run
that didn't succeed is a warning about the run, with "run failed, but this
component verified" on each component whose files passed, and it blocks
in-app use only.

### Without the database

With a stamp, the files are checked even when the database is unreachable
or the repo fails to start: after a failed upgrade, for example. Everything read
from the database is then unknown: the run, the backup lock, the server's
facts. The Backup section is at best `incomplete`, and the command exits `1`,
so read the file checks yourself. The output starts like this (shortened):

```text
Preflight of backup 20261118-031700, in this backup directory. It restores nothing and is designed not to change anything.
From its files; no run was used. Checked: db against its sidecar, media against its sidecar.
The checks didn't finish: the run's record or the database couldn't be read. Files were still checked.

Backup: incomplete
  ok      set                 db: the backup's files were identified
  ok      sha256              kiln-db-20261118-031700.dump: matches the expected checksum
  ok      pg_restore          kiln-db-20261118-031700.dump: pg_restore lists the archive
  ok      file_changes        no change was seen between the first and last read; this isn't atomic and can become out of date
  unknown run_record          the run couldn't be read, so whether it disagrees with these files isn't known
  unknown in_progress         the backup lock couldn't be read, so a backup may still be writing this set
```

A run id needs the database to be looked up. Without it, `preflight` with an
id stops with the code `id_needs_database`; use the stamp.

### Only the database or only the media

`--components db` checks the dump alone, and `--components media` the media
set alone. The database result doesn't depend on the media, and a media-only
check doesn't look for `pg_restore` or the key. Without `--components`,
every component the backup has is checked. A component you name that the
backup doesn't have blocks (`component_missing`).

For media, the In-app restore section reports this site's media storage
(`local`, `s3` or `other`, and for local storage whether `public/` and
`private/` share one root) as a fact. It says nothing about the archive.

### What it checks against, and when

- **This backup directory, not this node.** It reads the files in the
  `BACKUP_DIR` this command is configured with. When the run was recorded in
  another backup directory, it warns (`other_directory`) and still checks
  the files here against the run's checksums. A matching directory id
  doesn't show which host this is, since a directory can be shared or
  cloned. Nothing is fetched from a destination: a file that isn't here
  blocks (`file_not_here`).
- **Not atomic, and it can go out of date.** It looks at each file's type,
  device, inode, size, modification and change times before the first hash
  and after the last archive read. A difference blocks (`files_changed`).
  Files are opened by name and times are compared in whole seconds, so a
  change between the two looks can be missed, and the answer can be out of
  date as soon as it is printed. Check again right before you restore.
- **A backup still being written isn't read.** When the backup lock holds the
  stamp, or the set has a `.partial` or unfinished work, it blocks
  (`in_progress`). When the lock couldn't be read, the check is unknown.
- **The dump is read without a database.** `pg_restore` lists the archive
  and prints only its `schema_migrations` table, so the dump's migration
  versions can be compared with this release's. It is never given
  `--dbname`, connection settings or secrets. Only `pg_restore` 12 or later
  is asked to read.
- **An encrypted component** (its files end `.age`, or its run says so) is
  checked only with a key: `--identity-file PATH`, else the configured key
  in key mode, as for [`verify`](#an-encrypted-backup). Each file is
  decrypted in full into nothing first (`decrypt`), then a dump's plaintext
  is streamed into `pg_restore`'s standard input for the listing and the
  migration versions, never written to disk. From a pipe `pg_restore` can't
  seek, so reading the versions decrypts most of the dump again. Both reads,
  the listing and the versions, get one more second per 4 MiB of plaintext
  on top of their 2 minutes, within the command's 3 hours. A file that doesn't decrypt
  blocks with `wrong_key` (its `values` are the key ids it needs),
  `header_damaged`, `wrong_key_or_damaged` or `encrypted_damaged`. A key on
  a node without ML-KEM-768 blocks (`no_ml_kem`); it is never skipped here.
  Without a key the component blocks (`encrypted`), and its detail names
  `--identity-file` and the `age -d` command to decrypt each file first
  ([Encrypted backup files](backups.md#encrypted-backup-files));
  a configured key that can't be read blocks as `key_unreadable`. A key file
  that was given and can't be used ends the command (`identity_file_unreadable`,
  `identity_file_invalid`).
  Plaintext and `.age` data files of one component under one stamp are two
  backups, and block: as `run_and_files_disagree` when the backup's run
  records only one of them, as `ambiguous` when there is no run.

Every name it prints is escaped: control characters, line and paragraph
separators, direction overrides and bytes that aren't UTF-8 are written out
(`\n`, `\x{202E}`, `\xFF`), so a file name prints as plain text on one
line.

### Remaining risks

The help and the Mix task print this, as `KilnCMS.Backups.Restore.Report.risks/0`:

> Remaining risks: a command it starts could still create an empty file. It turns off Erlang's crash file before it reads a backup, and bin/backup also turns off core files. A core file or crash reporter could still save part of a backup if the operating system stops it, because turning off core files doesn't stop every crash reporter, and mix kiln.backup.preflight doesn't turn off core files. Turn off crash files, core files and crash reporters on the server. Only someone with access to the server can run this, so remote users can't trigger any of it.

In detail:

- **Erlang's crash file** (`erl_crash.dump`) is turned off in the command's
  VM before any backup is read. If that fails, nothing is read
  (`crash_files_on`).
- **Core files.** `bin/backup preflight` and `bin/backup verify` set both
  the soft and hard core file limits to 0 before they start the VM. If that
  fails, they print
  `bin/backup: couldn't turn off core files, so preflight read nothing` (or
  `verify`) on stderr and exit `1`. With `--json` it prints the JSON object of
  [Every command](#every-command) on stdout instead, with the code
  `core_limit`, and nothing on stderr. `mix
  kiln.backup.preflight` doesn't do this, and neither does calling the
  release's `eval` without `bin/backup`.
- **Crash reporters.** A core limit of 0 doesn't stop every crash reporter
  the operating system runs when it stops a process.
- **Empty files.** `pg_restore` and `df` run with a file size limit of 0, so
  the kernel refuses any write that would put data in a regular file. They
  could still create an empty one.

**Turn off crash files, core files and crash reporters on the server** that
runs this command. For example: set `ERL_CRASH_DUMP_SECONDS=0` in the
environment, a core limit of 0 for the service (`ulimit -c 0`, or
`ulimits: core: 0` in Docker Compose), and check where `kernel.core_pattern`
sends core dumps on Linux.

**Access to the host is what protects the files.** The command has no web
page, API or job behind it, and it is refused under `rpc`, so the only check
on who runs it is access to the host. The run's policy doesn't protect the
files, and a backup with no run is checked from its files alone. Only
someone with access to the server can run it.

### Not tested or unsupported

These setups haven't been tested. `preflight` may still work with them, but
treat what it says about the database with care:

- **A limited database role** (not the database's owner, not a superuser).
  Some database facts may then be `unknown`.
- **A read replica, or a connection pooler** (such as PgBouncer) between the
  app and the database. The facts come from whatever server the connection
  reaches, which may not be the one you restore to.
- **PostgreSQL client 18 with an archive from a server running 16 or 17.**
- **Stopping the command while it hashes a large file.** Stopping it
  (Ctrl-C, or killing its process) should leave nothing behind, but this
  hasn't been tested with a large file.

### It restores nothing

To restore, use `scripts/restore.sh` on the host: the restore runbook in
[Backups & restore](backups.md), or
[Restore after a failed migration](backups.md#restore-after-a-failed-migration).
`restore.sh` makes its own checksum check before it touches the database.
It also ends the sessions, sign-in links, API keys and invitations the dump
brings back, and holds every staff account but the admin named in
`RESTORE_KEEP_ADMIN` (or none, with `RESTORE_KEEP_ACCOUNTS=1`); `db` and
`end-access` refuse to run without one of the two. Preflight knows nothing
of the accounts in a dump, so it can't tell you whether the admin you mean
to keep is in it. The held accounts are approved afterwards on
**Accounts** (`/editor/accounts`)
([Approve accounts held after a restore](account-administration.md#approve-accounts-held-after-a-restore)).
`bin/backup preflight` doesn't replace the quarterly
[restore drill](backups.md#restore-drill-quarterly) either: only a restore
shows that a backup restores.

## See what retention would delete

1. Run:

   ```bash
   bin/backup prune
   ```

2. The first line is always the reminder that this is a report, followed by
   what would go here, each destination's pruning state, and what would go
   on each destination whose pruning is on:

   ```text
   Report only — nothing is deleted. A real prune runs inside every backup (bin/backup run).
   Would delete here (1; 5 kept):
     db/kiln-db-20261020-031700.dump, kiln-db-20261020-031700.sha256  (expired)
   Destinations:
     NAS (local): pruning on
       would delete there (1; 4 kept):
         db/kiln-db-20261013-031700.dump, kiln-db-20261013-031700.sha256  (expired)
   ```

`prune` never deletes. It is the dry run of the retention pass
([What retention deletes and what it keeps](backups.md#what-retention-deletes-and-what-it-keeps)):
it plans, then stops, writing no file, no `.good` or `.hold` marker and
nothing about a pruned file into History. **A real prune runs inside every
backup**, as the backup's prune step, under that backup's hold on the backup
lock ([ADR 0067](decisions/0067-a-backup-steps-temporary-files-are-its-own-and-only-their-rename-is-fenced.md)).
To prune now, start a backup with `bin/backup run`.

One thing it does do, because every retention pass does: **it imports
cron-made backups into History first**, so a backup cron wrote is judged
from its row. That writes History rows, as `rescan` would.

A report that can't be made (the import, the policy, the directory listing
or the History read failed) exits `1` with the reason. It is not a skipped
retention pass: the server log gets no error, only an info line "Backup
retention dry run couldn't plan: …", and the
`kiln_cms_backups_retention_skipped_count` counter doesn't move, so an alert
on that counter
([When retention is skipped or stops](backups.md#when-retention-is-skipped-or-stops))
fires only for a backup's own prune step.

For each destination, `prune` reports the pruning state: `on`, `off` (its
**Prune** setting, or for `BACKUP_RCLONE_REMOTE`, `BACKUP_RCLONE_REMOTE_PRUNE`)
or `blocked` with the reason (for example "it overlaps another backup
destination"). The Destinations tab shows the same state, worked out by the
same function. Disabled destinations aren't listed, but they still count when
deciding whether an enabled one overlaps them, as they do for retention.

Where the state is `on`, `prune` also lists the destination and runs the
destination's retention as a dry run, so it says what a backup's prune step
would delete there: only what this backup directory's in-app backups (or one
it adopted) recorded sending there, by the same rule
([Retention on a destination](backups.md#retention-on-a-destination)). Nothing is deleted
there and nothing is marked pruned in History. An `off` or `blocked`
destination isn't listed at all. Up to four destinations are listed at the
same time, and the whole set has 10 minutes. Each listing also has the same
time limit as in a backup (10 minutes). A dry run still going after the 10
minutes is stopped, and that destination's error is `timed_out`. Other
destinations' reports are kept, and they stay in the same order. A
destination whose listing fails, times out or crashes says
`couldn't plan: …` under its line, and the command exits `1` with the code
`destination_plan_failed`; the other destinations are still reported.

## Import the backups cron made

When `scripts/backup.sh` runs from cron, the application imports its backups
into History on its own. After you fixed what made an import fail (the server
log names it), import at once:

```bash
bin/backup rescan
```

You see `Rescanned this host's backup directory: 0 deferred, 0 failed, 1 imported, 0 pending, 0 reevaluated, 0 skipped`.
It clears the importer's backoff for every stamp first, so a stamp that
failed before is tried again now. A stamp that still fails exits `1` with
the code `import_failed`; the server log says why. `reevaluated` counts
backups History recorded as Interrupted that turned out to have finished
([If the run finished after all](backups.md#if-the-run-finished-after-all)),
and those whose status changed because their checksum sidecar is empty or
malformed, or was repaired
([A backup with an empty or malformed checksum sidecar](backups.md#a-backup-with-an-empty-or-malformed-checksum-sidecar)).

Without `--destinations`, `rescan` covers this host's backup directory only
(`"scope": "local"` in its JSON). Every rescan is recorded in the
[instance security log](security-events.md#the-instance-log), with no person
named.

## Find backups on the destinations

To add backups that are on a destination and not in History, for example after
the server or its database was rebuilt:

```bash
bin/backup rescan --destinations
```

It imports from this host first, then lists `BACKUP_RCLONE_REMOTE` and every
stored destination, disabled ones too. You see a line for each destination,
then what was added and what was not:

```text
Rescanned this host's backup directory: 0 deferred, 0 failed, 0 imported, 0 pending, 0 reevaluated, 0 skipped
Nas: 14 backup(s) there
Found on destinations: 0 conflicting, 0 failed, 1 incomplete, 11 known, 1 pending, 1 registered, 0 remaining, 0 skipped
  added 20261118-031700  db,media  1.2 GiB  on Nas
  not added 20261102-031700  incomplete: incomplete media set: missing part02  on Nas
```

A backup added this way **can't be removed from History, and retention never
deletes it**. Before you run it, read
[Rescan for backups missing from History](backups.md#rescan-for-backups-missing-from-history):
if another installation keeps its backups in the same place, those are added
too.

It can take up to 10 minutes. It exits `1` with `destination_failed` when a
destination couldn't be listed; the others are still done.

## From a checkout

In a checkout, each command is a Mix task, with the same flags, output, JSON
and exit codes:

```bash
mix kiln.backup.list --json
mix kiln.backup.run --components db --wait
mix kiln.backup.verify 20261126-031700
mix kiln.backup.preflight 20261118-031700 --components db,media --json
mix kiln.backup.prune
mix kiln.backup.rescan
```

Each task starts the application **without its job queues and without the
backup heartbeat**: Oban starts in manual mode (no queues, no plugins, never
the leader) and the heartbeat is off. A checkout pointed at a deployment's
database would otherwise start working off that deployment's jobs (its
mail, its webhooks, and the very backup it just asked for) and join the
backup lock as one more backup node.

So **`mix kiln.backup.run` only asks for the backup**; the serving
application runs it, as its queues pick up the steps. With no application
running against the same database (in development, `mix phx.server` in
another terminal), the backup stays queued. Every command is allowed from a
checkout, and `verify`, `preflight`, `prune` and `rescan` run in the task's
own VM against the backup directory the checkout is configured with.

`mix kiln.backup.preflight` is the exception: it doesn't start the
application at all, because starting it creates the media directories and
writes a probe file to each. Like `bin/backup preflight`, it loads the
checkout's config and starts only the database connection, and it checks a
stamp's files when there is no database. Mix may still compile the checkout
first. It doesn't turn off core files
([Remaining risks](#remaining-risks)).

## Run it in Docker

The official image has `bin/backup` in `/app/bin`, and `/app` is the working
directory. Run it in the running container:

```bash
docker compose -f docker-compose.prod.yml --env-file .env.prod exec app bin/backup list
```

Where the `app` service is in your default compose file, that is
`docker compose exec app bin/backup list`. `exec` matters: `run`, `rescan`
and `prune` talk to the application in that container, and `list`, `verify`
and `preflight` read the backup directory mounted there. `docker compose run --rm app bin/backup …` starts a
fresh container with no running application, where only `list`, `verify`
and `preflight` work. In either, `bin/backup preflight` checks the backup
directory mounted in that container:

```bash
docker compose exec app bin/backup preflight 20261118-031700 --components db,media --json
```

A core limit set by `bin/backup` inside the container covers that command
only; to turn off core files for the whole container, set it in the compose
file ([Remaining risks](#remaining-risks)).

## JSON output

With `--json`, every command prints exactly one JSON object and a newline on
stdout. A usage error is JSON too when `--json` is anywhere in the arguments.
Keys are only ever added, never renamed or removed. The keys of `prune` and
`rescan` are **provisional**: read them by name and ignore keys you don't
know.

Times are ISO 8601 strings, and atoms (statuses, kinds, codes) are strings.

### Every command

| Key | Value |
|---|---|
| `schema` | `1`. |
| `command` | The command (`"list"`, `"run"`, …); `null` on a usage error. |
| `ok` | `true` when `exit_code` is `0`. |
| `exit_code` | `0`, `1` or `2`, the process's exit status. |
| `error` | `null`, or `{"code": …, "message": …}`. The codes are under [What can go wrong](#what-can-go-wrong). |

### list

| Key | Value |
|---|---|
| `limit` | The `--limit` used. |
| `in_flight` | `null`, or the backup running now: `chain`, `stamp`, `resume`, `trigger`, `step`, `part`, `phase`, `acquired_at`, `components` and `waiting` (the request queued behind it, or `null`). |
| `runs` | The backups, newest first. Each has `id`, `stamp`, `status`, `origin`, `trigger`, `components`, `started_at`, `finished_at`, `error`, `offsite_status`, `dir_id`, `presence`, `in_flight` (it is the one running now), `resumable` and `artifacts`. |
| `runs[].artifacts[]` | One per component: `kind`, `name`, `bytes`, `verified` (as the backup recorded it), `sha256`, `parts` (the number of parts, or `null` for a single file), `presence` and `gone` (the files that are absent). |

### run

| Key | Value |
|---|---|
| `status` | `"started"`, `"queued"` or `"folded"`; `null` when the request was refused. |
| `chain` | The chain id: this backup's when it started, the running one's when queued or folded; `null` when refused. |
| `stamp` | The new backup's stamp when the lock already names it, else `null`. |
| `components` | What `--components` asked for, or `null` for everything. |
| `waited` | Whether `--wait` followed the backup. |
| `outcome` | With `--wait`: `"succeeded"`, `"failed"`, `"canceled"`, `"skipped"`, `"no_run"` (the chain ended without a backup) or `"timeout"`; else `null`. |
| `run` | After a wait, the backup's `id`, `stamp`, `status` and `error`; else `null`. |

A refused request carries only `status` and `chain`, both `null`, beside the
envelope. For example, `bin/backup run --components db --wait --json`, piped
through `jq`:

```json
{
  "chain": "5f0c7c1e-8a4b-4f3e-9d2a-1c6b7e0f3a92",
  "command": "run",
  "components": ["db"],
  "error": null,
  "exit_code": 0,
  "ok": true,
  "outcome": "succeeded",
  "run": {
    "error": null,
    "id": "0b6f5a3e-2d71-4c8e-a9f4-5e3d2c1b0a98",
    "stamp": "20261126-101500",
    "status": "succeeded"
  },
  "schema": 1,
  "stamp": null,
  "status": "started",
  "waited": true
}
```

### verify

| Key | Value |
|---|---|
| `run` | The backup: `id`, `stamp`, `status` and `dir_id`. Also present on `in_progress` and `lock_unreadable`, where it is the only key. |
| `verified` | `true` only when at least one file was hashed and no check failed. |
| `hashed` | How many files matched their digest. |
| `failed` | How many checks failed. |
| `dir_id_mismatch` | `true` when the backup was recorded against another node's backup directory. |
| `dir_id_error` | `null`, or why this host's backup directory id couldn't be read. |
| `artifacts` | One per component: `kind`, `name`, `recorded_verified` (what the backup recorded) and `result` (`"ok"`, `"failed"` or `"skipped"`). |
| `checks` | Every check made: `kind`, `file`, `check` (`"name"`, `"present"`, `"sha256"`, `"set_sha256"`, `"sidecar"`, `"pg_restore"` or `"decrypt"`), `result` (`"ok"`, `"failed"` or `"skipped"`), `code` (why it failed or was skipped, else `null`) and `detail` (a sentence). A `"decrypt"` check also has `key_ids`: the full key ids (`sha256:…`) the backup recorded for the file, `[]` when none. See [An encrypted backup](#an-encrypted-backup). |

### preflight

`error` is set only when there is no report (the codes are under
[What can go wrong](#what-can-go-wrong)); the envelope is then the only
content. Otherwise `error` is `null`, what was found is in `checks`, and `ok`
means only what `exit_meaning` says.

| Key | Value |
|---|---|
| `checks_finished` | `false` when the run's record or the database couldn't be read. `ok` is then `false`. |
| `in_app_restore_available` | Always `false` in this release. |
| `backup`, `runbook`, `in_app` | Each section's `result` (`"blocked"`, `"incomplete"` or `"no_blockers_found"`) and `counts` of its checks by result (`ok`, `warn`, `block`, `unknown`). See [What the sections mean](#what-the-sections-mean). |
| `unknown_count` | How many checks are `unknown`, across all three sections. |
| `set` | `stamp`; `source` (`"run"`, `"files"`, or `null` when the set was refused); `evidence`, what each checked component's files were checked against (`"run"` or `"sidecar"`); and `run`, `null` or the run's `id`, `status`, `origin` and `recorded_verified` (history only, [never read by a check](#where-the-expected-checksums-come-from)). |
| `components` | The components checked. |
| `checks` | Every check: `section`, `id`, `component` (`"db"`, `"media"` or `null`), `file` (a backup file name, or `null`), `result`, `known` (`false` when `result` is `"unknown"`), `code`, `detail` (fixed text for the code), `values` (migration versions, extension names, or for `wrong_key` the key ids the file needs, at most 20) and `count` (how many there were in all, or `null`). |
| `facts` | What was read, each as `known`, `value` and `code` (why it isn't known, else `null`): `pg_restore_major`; `archive` (`source_major`, `format`, `extensions`); `database` (`server`, `encoding`, `extensions_installed`, `extensions_available`, `size_bytes`, `role`, `replica`, and `migrations`, a count); `backup_directory_free_bytes`; and `media` (`storage` and `layout`, plain values). |
| `exit_meaning` | The sentence under [What exit 0 means](#what-exit-0-means). |

For example, `bin/backup preflight 20261118-031700 --components db --json`
for a backup imported from cron, piped through `jq`, with `checks` cut to
three and the extension lists shortened:

```json
{
  "backup": {
    "counts": {"block": 0, "ok": 11, "unknown": 0, "warn": 0},
    "result": "no_blockers_found"
  },
  "checks": [
    {
      "code": "checksum_matches",
      "component": "db",
      "count": null,
      "detail": "matches the expected checksum",
      "file": "kiln-db-20261118-031700.dump",
      "id": "sha256",
      "known": true,
      "result": "ok",
      "section": "backup",
      "values": []
    },
    {
      "code": "migrations_pending",
      "component": "db",
      "count": 0,
      "detail": "migrations of this release that the dump doesn't have",
      "file": null,
      "id": "migrations_pending",
      "known": true,
      "result": "ok",
      "section": "in_app",
      "values": []
    },
    {
      "code": "not_checked",
      "component": "db",
      "count": null,
      "detail": "not checked. Restore with the SECRET_KEY_BASE the backup was taken under: without it, the keys stored in the database can't be decrypted. Keep it with your backups",
      "file": null,
      "id": "secret_key",
      "known": false,
      "result": "unknown",
      "section": "runbook",
      "values": []
    }
  ],
  "checks_finished": true,
  "command": "preflight",
  "components": ["db"],
  "error": null,
  "exit_code": 0,
  "exit_meaning": "Exit 0 and JSON \"ok\" mean only that the checks finished and the backup section is neither blocked nor incomplete. They don't mean that a restore will work, and the runbook and in-app sections never change them.",
  "facts": {
    "archive": {
      "extensions": {"code": null, "known": true, "value": ["citext"]},
      "format": {"code": null, "known": true, "value": "custom"},
      "source_major": {"code": null, "known": true, "value": 17}
    },
    "backup_directory_free_bytes": {"code": null, "known": true, "value": 52613349376},
    "database": {
      "encoding": {
        "code": null,
        "known": true,
        "value": {"collate": "C.UTF-8", "ctype": "C.UTF-8", "encoding": "UTF8"}
      },
      "extensions_available": {
        "code": null,
        "known": true,
        "value": ["citext", "pg_trgm", "plpgsql", "vector"]
      },
      "extensions_installed": {
        "code": null,
        "known": true,
        "value": ["citext", "pg_trgm", "plpgsql", "vector"]
      },
      "migrations": {"code": null, "known": true, "value": 298},
      "replica": {"code": null, "known": true, "value": false},
      "role": {
        "code": null,
        "known": true,
        "value": {"createdb": true, "owner": true, "superuser": false}
      },
      "server": {
        "code": null,
        "known": true,
        "value": {"major": 17, "version": "170006"}
      },
      "size_bytes": {"code": null, "known": true, "value": 734003200}
    },
    "media": {"layout": "one_root", "storage": "local"},
    "pg_restore_major": {"code": null, "known": true, "value": 17}
  },
  "in_app": {
    "counts": {"block": 1, "ok": 8, "unknown": 2, "warn": 0},
    "result": "blocked"
  },
  "in_app_restore_available": false,
  "ok": true,
  "runbook": {
    "counts": {"block": 0, "ok": 2, "unknown": 3, "warn": 0},
    "result": "incomplete"
  },
  "schema": 1,
  "set": {
    "evidence": {"db": "run"},
    "run": {
      "id": "7d1e9c42-5b3a-4f8e-8c61-2a9f0e4b7d35",
      "origin": "imported",
      "recorded_verified": {"db": true},
      "status": "succeeded"
    },
    "source": "run",
    "stamp": "20261118-031700"
  },
  "unknown_count": 5
}
```

With no report, for example a stamp that is neither in History nor in this
backup directory, the command exits `1`:

```json
{
  "command": "preflight",
  "error": {
    "code": "not_found",
    "message": "no backup 20200101-000000 is recorded, and this backup directory holds no files under its stamp"
  },
  "exit_code": 1,
  "ok": false,
  "schema": 1
}
```

### prune (provisional)

| Key | Value |
|---|---|
| `report_only` | Always `true`. |
| `would_delete` | What retention would delete here: `stamp`, `kind`, `sub` (`"db"` or `"media"`), `files` and `reason_code` (`"expired"`). `null` when retention couldn't plan. |
| `kept` | How many units it would keep, or `null`. |
| `last_good` | `{"db": …, "media": …}`: the newest verified stamp of each, or `null`, which the `.good` markers would name. |
| `destinations` | Each enabled destination, `BACKUP_RCLONE_REMOTE` first when it is set: `key`, `name`, `kind`, `state` (`"on"`, `"off"` or `"blocked"`), `reason_code` and `reason` (both `null` unless blocked), and `would_delete`, `kept` and `error` (below). `reason_code` names why retention can't run there, for example `"env_overlap_unknown"` (a destination that can't be compared with `BACKUP_RCLONE_REMOTE`), `"destination_overlap_possible_sftp"` or `"destination_overlap_possible_webdav"` (another SFTP or WebDAV destination's folder is inside or around this one's), `"destination_overlap_possible_plugin"` (a plugin's destination that tells where it writes, while another plugin's destination, or one of its own kind that can't tell, is stored), `"location_timed_out"` (its plugin didn't say within a second where it writes; the next backup asks again), `"plugin_unanswered"` (a plugin didn't say within a second, or failed, when asked whether the destination can be pruned), or, on the `BACKUP_RCLONE_REMOTE` row, `"destination_s3"`, `"destination_sftp"` or `"destination_webdav"` (a stored destination of that kind exists) or `"destination_unknown"` (a plugin's destination exists); `reason` is the sentence the run's log gives. |
| `destinations[].would_delete` | Where `state` is `"on"`: what that destination's retention would delete there, as in `would_delete` above. `null` when the state is `"off"` or `"blocked"`, when its dry run failed, or when retention couldn't plan here. |
| `destinations[].kept` | How many units it would keep there, or `null` as for `would_delete`. |
| `destinations[].error` | `null`, or `{"code": …, "message": …}` when its dry run failed: for example `"list"` (the listing failed or timed out), `"dir_id"` (this backup directory has no `.kiln-dir-id` yet, so nothing there is its to delete), `"policy"`, `"undecryptable"`, `"timed_out"` (still going when the report's 10 minutes ran out) or `"crashed"` (it stopped on an unexpected error, whose text isn't shown). |
| `in_flight` | As in `list`. |

### rescan (provisional)

| Key | Value |
|---|---|
| `scope` | `"local"`: this host's backup directory. `"destinations"`, with `--destinations`: that directory and the destinations. |
| `summary` | The importer's counts: `imported`, `pending` (not settled yet), `skipped`, `failed`, `deferred` (waiting out a backoff) and `reevaluated` (Interrupted rows rewritten because their backup finished after all, and rows whose checksum sidecar was found empty or repaired). `null` when the rescan couldn't run. |
| `destinations` | Only with `--destinations`, as are the keys below. Each destination: `key`, `name`, `kind`, `state` (`"listed"`, `"failed"`, or `"unsupported"` when its kind can't list files), `sets` (how many backups are there) and `error` (`null` unless it failed). |
| `counts` | Of the backups on the destinations: `registered` (added), `known` (already in History), `pending` (too new, or still being imported from this host), `incomplete`, `conflicting` (copies that differ), `failed` (couldn't be written), `skipped` (an impossible or future date in the name) and `remaining` (left for the next rescan). |
| `registered` | What was added: `stamp`, `components`, `bytes` and `destinations` (names). |
| `not_recorded` | What was found and not added, at most 100: `stamp`, `reason` (`"incomplete"`, `"conflicting"` or `"failed"`), `detail` and `destinations`. |

In `list`, a backup found on a destination has the `origin` `"found"`; the
text output shows it as `imported`.

## What can go wrong

| Code | Exit | Command | Meaning and what to do |
|---|---|---|---|
| `usage` | 2 | any | The arguments are wrong; the message says which, and the usage follows in text mode. |
| `runs_beside_node` | 2 | `verify`, `preflight` | The command reached the serving node, where it is refused before any work. Run it through `bin/backup`, which uses `eval`. |
| `needs_running_node` | 1 | `run`, `rescan`, `prune` | The command was started beside the node, where it is refused. `bin/backup` sends it through `rpc`; check that the application is up. |
| (no JSON) | non-zero | `run`, `rescan`, `prune` | The application isn't running, so `bin/kiln_cms rpc` can't reach it and prints its own error. Start the application, or check its node name and cookie. |
| `database_unreachable` | 1 | `list`, `verify` | The database can't be reached. On the host, `scripts/backup.sh verify` checks the newest backup's files without it. |
| `read_failed` | 1 | `list`, `verify` | History couldn't be read for another reason; the message has it. |
| `queue_busy` | 1 | `run` | A backup of another kind (a fresh one, or a resume) is already queued. Ask again once it has started. |
| `disabled`, `no_database_url`, `no_pg_dump`, `no_pg_restore`, `no_media_dir`, `invalid_components`, `forbidden` | 1 | `run` | The request was refused, as the Backups page would refuse it: backups turned off (`BACKUP_ENABLED=false`), no database URL, a tool missing, no media directory for `--components media`, or the backup system actor refused. |
| `queued`, `not_started` | 1 | `run --wait` | Another backup is running, so there is nothing of this request's own to follow. The request stands. See [Start a backup and wait for it](#start-a-backup-and-wait-for-it). |
| `failed`, `canceled`, `skipped`, `no_run` | 1 | `run --wait` | How the backup ended. History has the details. |
| `timeout` | 1 | `run --wait` | `--timeout` was reached. The backup carries on. |
| `not_found` | 1 | `verify` | No backup with that stamp or id is in History. |
| `invalid_stamp` | 1 | `verify` | The History row's own stamp isn't a valid backup stamp, so no file name is built from it and nothing is read. |
| `in_progress` | 1 | `verify` | The backup is still being written. Verify it once it has finished. |
| `lock_unreadable` | 1 | `verify` | The backup lock couldn't be read, so nothing was checked. Try again. |
| `not_verified` | 1 | `verify` | At least one check failed; the `checks` say which file and why. |
| `nothing_local` | 1 | `verify` | None of the backup's files is on this host's disk (pruned, or off-site only). |
| `not_found` | 1 | `preflight` | "no backup … is recorded, and this backup directory holds no files under its stamp", or for a run id, "no backup with id … is recorded". Check the stamp with `bin/backup list` or `ls BACKUP_DIR/db BACKUP_DIR/media`. |
| `not_found_here` | 1 | `preflight` | "this backup directory holds no files of backup …, and its run couldn't be read". The stamp has no files here, and with no run to read, there is nothing to check. |
| `id_needs_database` | 1 | `preflight` | "a run id can't be looked up without the database; use the backup's stamp instead". |
| `read_refused` | 1 | `preflight` | "the backup system actor was refused the run; nothing was checked". The run's policy refused the read. A refusal is never taken to mean that there is no run, so no file is checked. |
| `crash_files_on` | 1 | `preflight`, `verify` | "Erlang crash files couldn't be turned off, so nothing was read" (for `verify`, which turns them off only when it decrypts: "…so nothing was decrypted or checked"). |
| `deadline` | 1 | `preflight`, `verify` | "the checks were stopped at their time limit, so there is no result". `preflight` has 3 hours; `verify`, only when it decrypts, 24. Any command it started is stopped with it. |
| `internal` | 1 | `preflight`, `verify` | "the checks stopped on an unexpected error, so there is no result". The error's text is dropped. Run it again; if it keeps happening, report it. For `verify`, only when it decrypts. |
| `identity_file_unreadable` | 1 | `verify`, `preflight` | "the --identity-file couldn't be read; nothing was checked". Check the path and its permissions. |
| `identity_file_invalid` | 1 | `verify`, `preflight` | The `--identity-file` doesn't hold exactly one age post-quantum key (`AGE-SECRET-KEY-PQ-1…`, from `age-keygen -pq`); nothing was checked. Its content is never printed. |
| `core_limit` | 1 | `preflight`, `verify` | "couldn't turn off core files, so preflight read nothing" (or `verify`): `bin/backup` couldn't set the core file limit to 0, so it didn't start the command. Without `--json` it prints `bin/backup: ` and the message on stderr. See [Remaining risks](#remaining-risks). |
| `destinations_unreadable` | 1 | `prune` | The stored destinations couldn't be read. The local report is still printed. |
| `destination_plan_failed` | 1 | `prune` | The dry run on one or more destinations failed; the message names them, and each one's `error` says why. Everything else is still reported. |
| `import`, `read_runs`, `policy`, `ls`, `lstat`, `crashed` | 1 | `prune` | Retention couldn't plan: the import of cron's backups, the History read, the retention policy, or the directory listing failed. Not counted as a skipped retention pass: the server log gets an info line and `kiln_cms_backups_retention_skipped_count` doesn't move, so alert on the exit code instead (see [above](#see-what-retention-would-delete)). |
| `import_failed` | 1 | `rescan` | Some backups couldn't be imported; the server log says why. |
| `rescan_failed` | 1 | `rescan` | The rescan couldn't run, for example the directory couldn't be listed, another rescan is running, or the security log couldn't be written. The message says which. Nothing found on a destination was added. |
| `destination_failed` | 1 | `rescan --destinations` | One or more destinations couldn't be listed; each one's `error` says why. The others were done. |
| `register_failed` | 1 | `rescan --destinations` | One or more backups were found but couldn't be written to History; the server log says why. |

## What it does not do yet

- **Mark a backup verified.** `verify` reports only; see
  [Verify a backup](#verify-a-backup).
- **Restore or unlock.** Tracked in #2226 and #2239. Restoring is
  `scripts/restore.sh`, in [Backups & restore](backups.md), with
  `RESTORE_KEEP_ADMIN` or `RESTORE_KEEP_ACCOUNTS=1` set.
  [`preflight`](#check-a-backup-before-a-restore) checks a backup first and
  restores nothing.

`bin/backup` is a POSIX `sh` script for the Linux release; there is no
Windows version. No release smoke test in CI runs `bin/kiln_cms rpc`, so the
`rpc` path (`run`, `rescan`, `prune`) is covered by the tests of each piece,
not by one run through a built release.

Why the commands are split this way, and why `prune` only reports:
[ADR 0088](decisions/0088-the-backup-command-line-reads-beside-the-node-and-writes-inside-it-and-prunes-only-inside-a-backup.md).
