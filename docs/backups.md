# Backups & restore

What gets backed up, on what schedule, where copies live, and — the part that
matters — how to restore, including the quarterly restore drill. Tooling:
[`scripts/backup.sh`](../scripts/backup.sh) and
[`scripts/restore.sh`](../scripts/restore.sh) (plain shell + `pg_dump`/`tar`,
same on a laptop and on the VPS).

**TL;DR for the production VPS (Coolify / RackNerd):**

```cron
# /etc/cron.d/kiln-backup — nightly at 03:17 UTC, as a user that can reach PG
17 3 * * * kiln  DATABASE_URL=postgres://…/kiln_prod \
  MEDIA_DIR=/data/kiln/uploads \
  BACKUP_DIR=/var/backups/kiln \
  BACKUP_RCLONE_REMOTE=r2:kiln-backups \
  BACKUP_PING_URL=https://hc-ping.com/<uuid> \
  /opt/kiln_cms/scripts/backup.sh all >> /var/log/kiln-backup.log 2>&1
```

The app's `DATABASE_SSL` doesn't reach this line: when the database is on
another host, add `?sslmode=require` (or `verify-full`) to its
`DATABASE_URL` ([How the backup tools choose TLS](#how-the-backup-tools-choose-tls-2830)).

> **Client tools must be at least the server's major version** — a `pg_dump`
> older than the server refuses to run ("server version mismatch"), while a
> newer one dumps any server back to 9.2. On the VPS use
> `postgresql-client-18` (pgdg) or the server's own version; on
> macOS/Homebrew, put `/opt/homebrew/opt/postgresql@18/bin` (or your server's
> version) first on `PATH`.

---

## What must be backed up

Three things constitute a Kiln deployment's state. Losing any one of them loses
data or capability:

| What | Where it lives | How it's backed up |
|---|---|---|
| **Database** | Postgres (`DATABASE_URL`) — all content, versions, the event log, fired artifacts, Oban jobs, orgs/users, form submissions, webhook config, mail settings incl. the **encrypted DKIM private key** | `backup.sh db` → verified `pg_dump -Fc` |
| **Media** | Local adapter: the uploads root (originals + variants). S3 adapter (`S3_BUCKET` set): the bucket. Files attached to form entries (#2263) are in the **private** directory or bucket: a `KILN_MEDIA_ROOT` archive holds both directories, a `MEDIA_DIR` that names only the public one doesn't, and on S3 the private bucket needs its own provider-side backup | Local: `backup.sh media` and the in-app **Back up now** both → one `tar.gz`, or several independent `tar.gz` parts for a library bigger than 400 MB ([below](#media-backups-in-parts-2218)). S3/R2: provider-side (below) |
| **Secrets/env** | Coolify environment variables — above all **`SECRET_KEY_BASE`**, plus `DATABASE_URL`, S3 creds, OIDC/SMTP config, rclone's configuration, the [backup encryption key](#encrypting-backups) when one is set (a key file, or a key kept offline, isn't in the environment: copy it separately), and where each [backup destination](#send-backups-to-several-destinations) writes with its credentials | Manual: keep a copy in your password manager, refreshed whenever an env var or a destination changes |

> **`SECRET_KEY_BASE` is part of the backup.** `KilnCMS.Keys.Vault` encrypts
> database-stored key material (e.g. the DKIM private key) with a key **derived
> from `secret_key_base`**. A database restore booted under a *different*
> `SECRET_KEY_BASE` comes up fine, but every database-stored key is
> unrecoverable, and so is every webhook endpoint's URL and signing secret:
> nothing is delivered until you enter them again. Store it with the same care as the dumps — a dump without it
> is only a partial backup. Keep the value the backup was made under. A new
> value stops browser session cookies from decrypting, but the sign-in
> tokens and API keys stored in the database are signed or hashed
> independently of it and are not ended, so it is no way to secure a
> restored database: `restore.sh db` ends the stored access and holds the staff accounts itself ([what a restore ends](#what-a-database-restore-ends-and-what-it-does-not)),
> and the held accounts need approving before you reopen. Replacing
> it deliberately is its own procedure, with its own losses — the
> `SECRET_KEY_BASE` section of [`secrets-rotation.md`](secrets-rotation.md).

> **So is the backup encryption key, once you set one.** An
> [encrypted backup](#encrypting-backups) opens only with a key it was
> encrypted to, and the backup doesn't contain it. A key kept only on the
> server is lost with the server, and every backup encrypted to it alone
> goes too.

Not needed in backups: fired artifacts and search indexes are *derived* state —
they restore with the DB anyway, and can always be rebuilt (`mix kiln.refire_all`,
Meilisearch/embedding reindex) if stale.

## Schedule & retention

| What | Cadence | Local retention | Off-site |
|---|---|---|---|
| DB dump | nightly (cron above) | 14 days (`BACKUP_KEEP_DAYS`), and always the newest good one ([below](#what-retention-deletes-and-what-it-keeps)) | every dump, via `BACKUP_RCLONE_REMOTE`, and for in-app backups to every [destination](#send-backups-to-several-destinations) |
| Media archive (Local adapter) | nightly, same run | 14 days, all parts of a set together, and always the newest good one | every part and sidecar |
| Media (S3/R2 adapter) | continuous | — | bucket **versioning + lifecycle** (e.g. keep noncurrent versions 30 days), or a nightly `rclone sync` to a second bucket/provider |
| Secrets/env snapshot | on change | — | password manager |
| **Restore drill** | **quarterly** | — | recorded below |

The cadence above is host cron's. An in-app schedule, set up on the
**Schedule** tab of the Backups page, can take the database and media backups
instead
([Schedule backups in the app](#schedule-backups-in-the-app), part of #2219);
run one or the other on each component, not both, or each window takes two
backups. A schedule can also keep its own backups longer or shorter than
`BACKUP_KEEP_DAYS`, or keep its newest N however old
([Set how long a schedule keeps its backups](#set-how-long-a-schedule-keeps-its-backups)).

Implied objectives with the nightly cadence: **RPO ≤ 24 h** (worst case, one day
of content; tighten by raising the cron frequency, or with an in-app schedule
every 2, 4, 8 or 12 hours ([Back up more often than daily](#back-up-more-often-than-daily)) —
dumps are cheap at this DB size), **RTO ≈ 1 h** (fresh-VPS walkthrough below). If either stops being
acceptable, step up to WAL-based point-in-time recovery (pgBackRest / wal-g) —
deliberately *not* the default here, because a verified nightly dump you have
drilled beats a PITR setup you haven't.

Rules that make this a strategy rather than a script:

- **A backup that isn't verified doesn't count.** `backup.sh` runs
  `pg_restore --list` / `tar -tzf` on everything it produces and deletes the
  file on failure, loudly. Both paths also record a SHA-256 of every file, so a
  copy that was damaged later can be told from one that was never good.
- **A backup that only lives on the VPS doesn't count.** The threat model is
  losing the VPS. Set `BACKUP_RCLONE_REMOTE` (R2/B2/S3 — any rclone remote),
  and for in-app backups add [destinations](#send-backups-to-several-destinations)
  (an S3-compatible bucket, a NAS directory, another rclone remote). An
  off-site copy that fails surfaces: cron exits non-zero, and the app marks
  the run `Failed` when it reached no destination, or `Succeeded` but
  **Partly off-site**, with the backup alarm raised, when it reached some
  ([When a backup reaches only some destinations](#when-a-backup-reaches-only-some-destinations)).
- **Only the file that verified leaves the host.** Each file (the dump, every
  media part, every `.sha256` sidecar) is hashed again immediately before its
  own off-site copy and compared with the SHA-256 recorded when it verified. A
  file that changed in between is not uploaded and the run fails
  ([When an off-site copy is refused](#when-an-off-site-copy-is-refused)).
- **Silence must be an alarm.** Set `BACKUP_PING_URL` to a
  [healthchecks.io](https://healthchecks.io)-style check: the *absence* of the
  nightly ping alerts you. Cron `MAILTO` alone tells you about loud failures,
  not about cron quietly not running. Kiln's own
  [backup reports](#reports-and-alerts-2229) are the same kind of signal: a
  run that failed or reached only some destinations is emailed and shown in
  the bell, but a backup that never starts sends nothing. The overview's red
  strip catches that once the last good backup is older than
  `BACKUP_STALE_AFTER_HOURS`, and only while someone looks at it; the ping is
  what alerts you from outside. `BACKUP_PING_URL` is cron's alone; an in-app
  schedule pings a check of its own
  ([Ping an outside check after each scheduled backup](#ping-an-outside-check-after-each-scheduled-backup)).
  In the app, a destination no backup has
  reached within its threshold raises the backup alarm too
  ([Check that each destination is still reached](#check-that-each-destination-is-still-reached)).
- If Postgres runs as a **Coolify-managed database resource**, also enable
  Coolify's built-in scheduled backups to S3 — belt and braces; the host cron
  works regardless of how PG is run.

### What retention deletes and what it keeps

Both paths delete old local backups. The app does it during every in-app
backup, once that backup's own files have verified and before its off-site
copy; a backup whose own files failed prunes nothing. `backup.sh` does it at the
end of a `backup.sh all` that succeeded, and on its own as `backup.sh prune`.
Neither touches `BACKUP_RCLONE_REMOTE`. A destination added on the
**Destinations** tab is pruned by the app, after each backup reaches it, when
its **Delete its old backups (retention)** box is ticked
([Retention on a destination](#retention-on-a-destination)).

`BACKUP_KEEP_DAYS` (default 14) is the age at which a backup **may** be
deleted, not a promise that it will be. "Older than `BACKUP_KEEP_DAYS`" means
what `find -mtime +N` means: at least N + 1 whole days old. With the default, a
dump 14 days and 6 hours old stays and one 15 days old may go.

Both paths read the value the same way: a whole number of days from 1 to
2147483647, with surrounding spaces, a leading `+` and leading zeros allowed.
Blank or unset means 14. Anything else (`0`, `-1`, `14d`, `1.5`) also means 14,
with a warning; `backup.sh all` and `backup.sh prune` write it to stderr:

```text
warning: BACKUP_KEEP_DAYS=14d is not a whole number of days from 1 to 2147483647; using 14
```

`0` is not "keep nothing" and `14d` is not 14: guessing either way would delete
backups or keep them forever. (Before #2727 the script used the value
unchecked.)

**The unit is one component of one stamp.** A stamp's database dump and its
sidecar are one unit; its media archive (or every part of it) and the media
sidecar are another. Each unit is aged by its own newest file and deleted
whole: the data files first, the sidecar last, so a unit that stops half-way
still has its checksums. The two components of a stamp come and go
independently, so an old dump can be deleted while the same stamp's newer media
stays. A resumed backup is the usual case: its dump keeps the time of the first
attempt, while the parts the resume rebuilt are newer. With a very small
`BACKUP_KEEP_DAYS`, that dump can age out before its media does.

**Keep rules.** For each unit, the first rule that holds decides:

1. **Recovery point.** A `kiln-<stamp>.keep` marker in `db/` or `media/` keeps
   both components of that stamp, however old
   ([below](#keep-a-backup-as-a-recovery-point)). A unit whose History row
   says a [rescan found it on a destination](#rescan-for-backups-missing-from-history)
   (#3838), or has an origin this release doesn't know (#2225), is kept the
   same way (app only): restore-only and never pruned. It holds no place
   under rules 3 to 5, and the app names it in a
   [hold marker](#the-hold-markers) so cron keeps it too. So is every unit of
   a stamp [held before an editor operation](#backups-held-before-an-editor-operation)
   (app only, #2228), in this directory and on every destination, until its
   hold ends.
2. **In flight.** The stamp has a `.work/<stamp>/` directory, or a `.partial`
   file of that unit younger than an hour, or (app only) its History row is
   still `Running`. This is what keeps the backup doing the pruning, and one
   still being written by cron or another job, out of reach.
3. **Newest verified.** The newest unit of its kind, by stamp, that is complete
   on disk and belongs to a `Succeeded` run whose artifact of that kind is
   verified (app-made) or present (imported from cron, which is never
   verified). The app never deletes it. Cron has no History, so it learns
   which unit this is from the app's
   [last-good marker](#the-last-good-marker) and keeps that.
4. **Newest complete.** The newest unit of its kind, by stamp, that is complete on disk,
   whatever its run says. `backup.sh prune` keeps the same one, so the two
   prunes together cannot empty a component.
5. **A schedule's keep count.** A schedule that keeps its newest N keeps, for
   each component it backs up, its own newest N backups and the newest N of
   its own and cron's together, however old. Only good units count: complete
   on disk, of a `Succeeded` run as in rule 3, not in flight, of a plausible
   stamp, and not a recovery point or held before an editor operation.
6. **Unrecorded.** A unit with no History row, with a `Skipped` row, or whose
   row records no artifact of that kind is deleted once it is older than the
   component's floor (below).
7. **A schedule's own age.** A backup a schedule made is deleted once it is
   older than that schedule's **Keep for (days)**, which can be shorter or
   longer than `BACKUP_KEEP_DAYS`.
8. **Cron's and orphaned backups.** A backup imported from cron, or one a
   schedule made that no live schedule backing that component up claims any
   more (the schedule was deleted, or no longer backs that component up), is
   deleted once it is older than the component's floor.
9. **Age.** Anything else (a **Back up now**, a console backup) is deleted
   once it is older than `BACKUP_KEEP_DAYS`.

A component's **floor** is the longest of `BACKUP_KEEP_DAYS` and the **Keep
for (days)** of every schedule that backs that component up: no backup a
schedule did not make ages out sooner than one it did. Without schedules, or
with schedules that set no keep values, rules 5 to 8 come down to rule 9 and
retention is `BACKUP_KEEP_DAYS` for every backup, as before
([Set how long a schedule keeps its backups](#set-how-long-a-schedule-keeps-its-backups)).

Rules 3 and 4 choose only among units that are not in flight and whose stamp is
a real date and time no more than a day ahead of the clock. A backup still being
written, a misnamed file or a future-dated stamp never takes the slot from the
last finished backup.

**Complete on disk** is judged from the final files alone. A database unit
needs its dump; a media unit needs either the single archive and no parts, or
parts `01` to `N` with no gap, no single archive beside them, and the media
sidecar. Each of those must be a regular, non-empty file: a symlink, a
directory or an empty file does not count. A `.partial` younger than an hour
makes the unit in flight; an older one is ignored.

**An empty or malformed checksum sidecar.** A dump or single archive needs no
`.sha256` beside it, but an empty (0-byte) one makes `restore.sh` refuse the
backup, and so does one with a malformed line or the wrong files in it. The
app therefore doesn't count such a unit as verified, complete or toward a
schedule's keep count, so an older good backup is kept instead. That lasts
until a newer good backup exists, also once History shows the repaired one as
**Succeeded** again, because the import doesn't compare the new checksums with
the data. It covers the database and media of that run alike. The refused one, a set of parts included,
is kept too, for as long as it would have been with its sidecar intact, because
its data can still be saved ([repair it](#a-backup-with-an-empty-or-malformed-checksum-sidecar)). `backup.sh prune`
doesn't look for this, so the app gives both a
[hold marker](#the-hold-markers). Whether a sidecar is malformed is judged by
the import of cron's backups, which every prune by the app runs first. For a
backup the app made itself, only an empty one counts.

**What this means for the disk.** When backups stop (cron not running, every
run failing), the last good backup of each component stays past
`BACKUP_KEEP_DAYS` instead of being pruned away. Budget for up to two units per
component older than the window (the newest verified and the newest complete
can be different stamps), up to four more while an empty or malformed checksum sidecar costs
a newer backup its place, plus every recovery point and every backup held
before an editor operation, plus for cron any unit a
stale [last-good marker](#the-last-good-marker) still names, plus what the
schedules keep beyond `BACKUP_KEEP_DAYS` (their keep counts and longer keep
days).

**Never deleted by retention:** symlinks, directories, `.work/`, and
recovery-point markers. `.partial` files are cleared by two narrower rules,
each of which lets History read the stamp first: the start of every in-app
backup removes those whose stamp has a History row once every file of that
stamp is more than an hour old, and `backup.sh prune` removes those of a run
killed outright once every file of that stamp is 12 hours old
([When a cron run is killed outright](#when-a-cron-run-is-killed-outright-2478)).
Last-good and hold markers are never aged either; the app moves them itself
([The last-good marker](#the-last-good-marker),
[The hold markers](#the-hold-markers)). A `kiln-*` file in `db/` or `media/` that belongs to no
unit, such as a part named `part001` instead of `part01`, is a stray: the app
deletes it once it is older than `BACKUP_KEEP_DAYS`, and `backup.sh` leaves it
alone. The one exception is a file kept after its off-site copy was refused,
`<name>.refused-<stamp>`: both prunes delete it once it is older than
`BACKUP_KEEP_DAYS` counted from the refusal as well as from its mtime
([When an off-site copy is refused](#when-an-off-site-copy-is-refused)).

In History, a run whose dump retention removed while its media is still on disk
reads `Database: pruned (retention)` beside `Media: on disk`
([Backup history](#backup-history-2217)).

### Keep a backup as a recovery point

Pin one backup, say one you want to keep past `BACKUP_KEEP_DAYS`, so retention
never deletes it. (The boot pins the backup it takes before migrations by
itself; see [Backups before risky operations](#backups-before-risky-operations-2228).) You need a shell on the host, as the user that runs the backups. The Backups
page shows recovery points but cannot set or release one.

1. Find the backup's stamp: the `YYYYMMDD-HHMMSS` (UTC) in its file names.

   ```bash
   ls /var/backups/kiln/db/
   # kiln-db-20261020-031700.dump  kiln-db-20261020-031700.sha256  …
   ```

2. Create the marker in `db/` or `media/`. One marker pins both components of
   the stamp.

   ```bash
   touch /var/backups/kiln/db/kiln-20261020-031700.keep
   ```

3. The next prune, in-app or cron, keeps every file of that stamp. Nothing is
   printed for a kept backup; `backup.sh prune` prints only the files it
   removes.
4. Open **Backups** (`/editor/backups`) as a platform admin. The backup's row
   in **History** now carries a **Recovery point** badge (one per row, whether
   the marker is in `db/` or `media/`). The page reads the marker from this
   server's `BACKUP_DIR` whenever it loads History, so reload the page if it
   was already open.

To release it, delete the marker. The backup then ages like any other, so one
already older than `BACKUP_KEEP_DAYS` goes at the next prune unless it is the
newest verified or newest complete one.

Things to know:

- To both prunes, only the marker's name counts. It can be an empty file, a
  directory or a symlink, and neither reads its contents. Kiln reads a
  marker's contents and modification time only to tell its own markers from
  yours ([below](#the-recovery-point-marker-and-the-status-file)). Don't
  start yours with `kiln-keep:`.
- The name must be exactly `kiln-<stamp>.keep` with a full stamp.
  `kiln-20261020.keep` pins nothing, and is left alone too.
- Retention never creates or deletes a `.keep`. A marker whose backup is gone
  is harmless. Two other parts of Kiln make markers of their own:
  - the [backup before release migrations](#backups-before-risky-operations-2228)
    makes one when a boot migrates, and removes it once the migrations
    succeed. After a failed migration it stays until a later boot reuses that
    backup and succeeds, or you delete it
    ([the marker and the status file](#the-recovery-point-marker-and-the-status-file));
  - a [hold before an editor operation](#the-marker-a-hold-puts-on-its-backup)
    makes one as its operation is claimed, and removes it once the hold ends.

  Each removes only a marker it made, and only while nobody has changed or
  touched it, so a marker you made for the same stamp stays. To keep one of
  Kiln's for good, run `touch` on it. If it doesn't hold a whole
  `kiln-keep:v1:` token, replace what it holds (`echo keep >`) instead.
- Markers live on this host's disk, not in the database, so they survive a
  database restore. `rclone sync` of `BACKUP_DIR` copies them like any file.
- Rolling back to a release before markers existed: its in-app prune does not
  honor them, and deletes a marker itself once the marker file is older than
  `BACKUP_KEEP_DAYS`.

**See what the app would delete.** A dry run plans without deleting. Run it
against the live app with `rpc` (as in [deploy.md](deploy.md)), since it reads
History. It imports cron-made backups into History first, as every retention
run does. A dry run that can't plan returns `{:error, reason}` without the
error log and the `kiln_cms_backups_retention_skipped_count` increment a real
pass gives, so it never reads as a failed prune.

In a release, `bin/backup prune` runs this same dry run and prints the plan,
with `--json` for scripts ([Backups from the command line](backup-cli.md)).
The raw form:

```bash
bin/kiln_cms rpc 'KilnCMS.Backups.Retention.run(KilnCMS.Backups.dir(), dry_run: true) |> IO.inspect()'
```

It returns `{:ok, %{deleted: [], units: 0, stopped: nil, plan: plan}}`. Each
entry of `plan.delete` and `plan.keep` names its unit, its files and the rule
that decided. For example, the plan for this directory with
`BACKUP_KEEP_DAYS=7`, a recovery point on `20261020-031700`, and none of the
stamps in History yet (reformatted):

```text
db/    kiln-20261020-031700.keep
db/    kiln-db-20261020-031700.dump   kiln-db-20261020-031700.sha256   (19 days old)
db/    kiln-db-20261025-031700.dump   kiln-db-20261025-031700.sha256   (14 days old)
db/    kiln-db-20261107-031700.dump   kiln-db-20261107-031700.sha256   (today)
media/ kiln-media-20261025-031700.tar.gz                               (14 days old)
```

```elixir
%{
  delete: [
    %{stamp: "20261025-031700", kind: :db, sub: "db",
      files: ["kiln-db-20261025-031700.dump", "kiln-db-20261025-031700.sha256"],
      reason: {:expired, :unrecorded, 7}}
  ],
  keep: [
    %{stamp: "20261020-031700", kind: :db, sub: "db",
      files: ["kiln-db-20261020-031700.dump", "kiln-db-20261020-031700.sha256"],
      reason: :recovery_point},
    %{stamp: "20261025-031700", kind: :media, sub: "media",
      files: ["kiln-media-20261025-031700.tar.gz"],
      reason: :newest_complete},
    %{stamp: "20261107-031700", kind: :db, sub: "db",
      files: ["kiln-db-20261107-031700.dump", "kiln-db-20261107-031700.sha256"],
      reason: :newest_complete}
  ],
  last_good: %{db: nil, media: nil},
  holds: %{db: [], media: []}
}
```

The `20261025-031700` dump goes while that stamp's media stays: it is the
newest complete media unit, and the newer `20261107-031700` stamp has no media.
`backup.sh prune` on the same directory removes the same two files. A kept
unit's `reason` is one of `:recovery_point`, `:pre_operation` (held before an
editor operation, rule 1), `:foreign` (found by a rescan, or an origin this release doesn't know,
rule 1), `:in_flight`, `:newest_verified`,
`:newest_complete`, `{:keep_count, schedule_ids}` (rule 5, with the ids of
the schedules whose count holds it), `:unrecorded`, `:schedule` (rule 7),
`:schedule_floor` (rule 8 when the floor is above `BACKUP_KEEP_DAYS`) or
`:keep_days`; a
deleted one's is `{:expired, rule, days}`, where `rule` is `:unrecorded`,
`:schedule`, `:schedule_floor`, `:keep_days` or `:stray`, and `days` the age
it was held to. Once the newest unit of a kind belongs to a succeeded run that verified it (or
imported it from cron), it reads `:newest_verified` instead. `plan.last_good`
is that newest verified stamp of each kind, or `nil` when there is none: what
the [last-good markers](#the-last-good-marker) should name. `plan.holds` lists
the stamps of each kind that the schedules' keep rules hold, that are of an
origin this release doesn't know, or that are held before an editor operation:
what the [hold markers](#the-hold-markers) should name. A dry run writes no
marker.

### The last-good marker

`kiln-<stamp>.good` tells `backup.sh prune` which backup of each component the
app last saw verified, so cron keeps it too (rule 3 above). Cron has no
History to work that out; the app writes the answer to disk. You don't create
these markers; this section is what to expect on the host and what to do when
one is left behind.

What it is:

- **An empty file in the component's own directory**, mode 0600. It pins only
  that component of that stamp: `db/kiln-20261107-031700.good` keeps that
  dump and its sidecar from `backup.sh prune`, never the media of the same
  stamp. A recovery point (`.keep`) pins both.
- **Only its presence counts.** `backup.sh prune` reads the directory listing,
  so an entry of that exact name of any kind (file, directory, symlink) keeps
  the unit; its contents are never read.
- **At most one per directory**, once the app has brought it in step: the
  newest verified dump in `db/`, the newest verified media set in `media/`.
  A component with no verified unit keeps whatever marker it already has.
- **It can name a cron-made backup.** A backup imported from cron counts as
  verified once its run is `Succeeded` and its file is present (rule 3), so the
  marker often lands on last night's cron set.

When the app writes it:

- **At the end of every successful in-app backup**, after the run is closed and
  its `.work/<stamp>/` is gone, while it still holds the backup lock. It imports
  cron's backups into History first, so the newest verified backup is chosen
  from both. A finish step that has lost the lock by then (it stalled long
  enough to be [taken back](#several-nodes-and-the-backup-lock)) writes no
  marker: the step that took over finishes the backup and syncs them (#3013).
  Two syncs for different backups could otherwise remove each other's
  markers.
- **Before every in-app prune deletes anything.** The prune runs during each
  in-app backup (the backup in progress is in flight, so the marker names the
  previous one at that point), and when you call
  `KilnCMS.Backups.Retention.run/2` yourself.
- **Every 15 minutes, from a scheduled job** (`KilnCMS.Backups.MarkerSyncWorker`,
  #2554), for the backups cron makes. It imports cron's backups into History,
  then moves the markers under the backup lock, so it never moves them at the
  same time as an in-app backup. While an in-app backup runs, the job writes
  nothing that slot: that backup moves the markers itself. The schedule is
  `KILN_BACKUP_MARKER_SYNC_CRON` (default `*/15 * * * *`; `false` turns it
  off). It runs in the app, so it needs the app to be running and to see
  `BACKUP_DIR`; on a node with no backup directory it does nothing and logs
  nothing. `BACKUP_ENABLED=false` does not stop it: that switch turns off the
  in-app backup path, and the marker exists for the cron path.
- **Never on a dry run, and never by `backup.sh`.** The script reads markers
  and writes none.

The new marker is written first, and the component's other `.good` markers are
removed only once it is there, so a cron prune that runs in between keeps both
units, never neither. The app itself does not read `.good` markers: it works out
the newest verified backup from History every time, so a stale marker pins
nothing in the app, and its unit ages there like any other. The reasoning is in [ADR 0041](decisions/0041-the-app-and-backup-sh-agree-on-what-to-keep-only-through-presence-only-marker-files.md).

**Turn it on.** Nothing to configure; you only need the new script on the host,
and the app able to see the backup directory.

1. Replace the host's copy of `scripts/backup.sh` (the one your cron line
   runs, `/opt/kiln_cms/scripts/backup.sh` in the cron line at the top of
   this guide) with this release's. An older copy
   ignores `.good` markers and can still delete the newest verified backup.
2. Check that the app sees the same `BACKUP_DIR` as cron (the same volume
   mounted at the path `BACKUP_DIR` names in the app's environment). A cron-only
   host whose app can't see the directory gets no marker.
3. Take an in-app backup, or wait for the scheduled job. With in-app backups
   the marker is there when the backup finishes. With cron only, it appears
   at the first scheduled run that can import the backup into History: any
   run once `manifest.json` names the backup's stamp (`backup.sh all` writes
   it), otherwise a run after the stamp's newest file is 10 minutes old (see
   *Cron's backups appear in History* below). With the default schedule,
   allow up to about 25 minutes after a cron backup finishes.
4. Open **Backups** (`/editor/backups`) as a platform admin. Under
   **History**, **Last-good marker (kept by backup.sh prune)** lists each
   component the deployment backs up (**Database**, and **Media** when media
   backups are configured) with the stamp its marker names, or "none yet"
   (or why it couldn't tell: [Backup history](#backup-history-2217)). The
   backup's row in History carries a **Last good: Database** and/or **Last
   good: Media** badge. Or list the backup directories on the host; each
   component with a verified backup has one marker:

   ```bash
   ls /var/backups/kiln/db/ /var/backups/kiln/media/
   # /var/backups/kiln/db/:
   # kiln-20261107-031700.good  kiln-db-20261107-031700.dump  kiln-db-20261107-031700.sha256  …
   #
   # /var/backups/kiln/media/:
   # kiln-20261107-031700.good  kiln-media-20261107-031700.sha256  kiln-media-20261107-031700.tar.gz  …
   ```

With the job turned off, or an app that can't see the directory, a deployment
that backs up only with cron gets no marker, and its prune keeps only the
newest complete set, as before.

**Several nodes.** The job runs once per slot across the cluster, and reaches
each backup directory by its id, `.kiln-dir-id`
([Several nodes and the backup lock](#several-nodes-and-the-backup-lock)).
While the job is on, each node's heartbeat (every 30 seconds) gives its
`BACKUP_DIR` an id if it has none (#2789), but only once the directory holds
backups (it has a `db/` or `media/` subdirectory). An empty directory, such as
the one the image creates on every replica or the mountpoint of a mount that
failed, never gets one. Each slot then:

- **syncs the directory of the node that picked up the job**, in place, with
  or without an id. One shared volume, where every node reads the same id, is
  covered every slot this way.
- **queues one sync for every other directory** whose id a node reported in
  the last 10 minutes (judged on the database's clock, so a node whose clock
  runs ahead still counts). When a node that beat in the last 180 seconds
  runs that directory's own queue, `backup_dir_<id>`, the sync goes there,
  and only a node with the directory picks it up
  ([Which node runs a step](#which-node-runs-a-step), #2845). Otherwise it
  goes to `default` and waits for a node that reads the id, putting itself
  back every 30 seconds up to 20 times (about 10 minutes); a node without
  the directory that picks it up moves it to the directory's queue once one
  runs. If none picks it up, the server log says "Backup last-good marker
  sync for backup directory `<id>` gave up: no node with that directory
  picked it up", and the next slot tries again. A sync left in a directory's
  queue that no node runs is canceled with the same line, after 5 minutes
  when the directory's node is up but its queue isn't running, and after 30
  when no node has reported the directory for 180 seconds
  ([Jobs left in a directory queue](#jobs-left-in-a-directory-queue)).

So with a `BACKUP_DIR` per host, each host's directory is synced in a slot
its node can reach: through the directory's queue, or, without one, as long
as its node picks up one of the about 21 releases of its queued sync in
those 10 minutes. The sync shares the directory's queue with the backup
steps, one job at a time, so it can wait behind a long step. A host whose
node is down is left out until its heartbeat is back.

Two things stop a directory getting an id, and leave it synced only in the
slots its own node happens to pick up the job:

- **The app can't write `BACKUP_DIR`.** The server log says, once per boot for each error,
  "Backup heartbeat: no id for the backup directory `<dir>` (`<reason>`). The
  last-good marker sync can't route to it, so it is synced only in the slots
  this node runs the sync job." Give the app's user write access to the
  directory (run cron and the app as the same user).
- **The job is off** (`KILN_BACKUP_MARKER_SYNC_CRON=false`). The heartbeat
  then creates no id; only an in-app backup does.

For as long as reading `BACKUP_DIR` hangs (a hard-mounted NFS export that
stopped answering, say), the node also reports no id, so the queued syncs
stop going to it until the directory answers again
([The backup-directory id read](#the-backup-directory-id-read-2848)). A job
already on such a node gives up after a bounded wait instead of holding an
Oban slot
([The marker sync on a hung backup directory](#the-marker-sync-on-a-hung-backup-directory-3079)).

**A cloned directory now always carries an id.** Copying a backup directory to
another host (`rsync`, a volume snapshot) copies its `.kiln-dir-id`, and two
directories with one id look like one: the sync for that id is queued once and
reaches whichever of the two picks it up. Leave the file out of the copy
(`rsync --exclude .kiln-dir-id`) or delete it on the copy, and the copy's node
gives it its own.

Things to know:

- **Don't delete a `.good` by hand while the app keeps it in step.** The app
  writes it again at the next backup or scheduled run anyway, and until then
  cron can delete the backup it named.
- **If you turn the job off and stop taking in-app backups**, the last marker
  of each component stays, and cron keeps that unit past `BACKUP_KEEP_DAYS`
  indefinitely. Delete the marker by hand when you want cron to age that
  backup. While the job runs, the marker moves to each newer verified backup
  on its own.
- **A marker the app cannot remove** (a directory or symlink of that name, or a
  file it has no permission to delete) pins its unit for cron indefinitely.
  The app leaves it, logs a warning, and emits the telemetry event below.
  Remove it by hand.
- **Rolling back to a release before 1.9.0.** Its in-app prune ignores
  `.good` markers and deletes each one as a stray once the marker file is older
  than `BACKUP_KEEP_DAYS`; harmless. If the host's `backup.sh` stays at this
  release, cron keeps honoring the markers that remain until then.
- **Rolling back to 1.9.x** stops the scheduled sync (those releases write the
  marker only from in-app backups and prunes). On a cron-only deployment the
  markers it wrote stay where they are, so cron keeps those two units past
  `BACKUP_KEEP_DAYS` until you delete the markers by hand.

**Watch it.** Each scheduled run that gets through (markers written, moved,
already right, or none to write because no backup is verified yet) emits
`[:kiln_cms, :backups, :last_good, :synced]` with measurements `%{count: 1}`
and metadata `%{dir: dir, db: stamp | nil, media: stamp | nil, held: n}`: the
newest verified stamp of each component, or `nil` for one with none (its
marker, if any, is left alone), and how many [hold markers](#the-hold-markers)
the directory has once the run is done, counted from the disk. A run skipped because an
in-app backup holds the lock emits nothing. On a cron-only deployment, an
alert on this event going quiet for an hour tells you the markers have stopped
moving.

**When a marker can't be moved.** The backup, prune or scheduled run still
succeeds or fails on its own terms; the marker is housekeeping, and the next
scheduled run tries again. Each of these logs a warning, and the first four
emit `[:kiln_cms, :backups, :last_good, :failed]` with measurements
`%{count: 1}`:

| Server log | Telemetry metadata | Meaning |
|---|---|---|
| `Backup last-good marker not updated: <reason>` | `%{reason: reason}` | After an in-app backup, before an in-app prune, or in a scheduled run: importing cron's backups, listing `db/`, `media/` or `.work/`, reading a file in them, or reading History failed. From a scheduled run it also covers the wait for the backup lock or one of its queries failing (`it crashed (…)`). No marker was written or removed. The reasons read as in [When retention is skipped or stops](#when-retention-is-skipped-or-stops). |
| `Backup last-good marker db/kiln-<stamp>.good couldn't be written (<reason>); the previous marker stays` | `%{kind: :db, stamp: stamp, reason: posix}` | The new marker could not be created, so the old one was left pinning the previous backup. A `reason` of `:eacces` is a permission problem on that directory. |
| `Couldn't remove old last-good marker db/kiln-<stamp>.good (<reason>)` | `%{marker: "db/kiln-<stamp>.good", reason: {:remove, posix}}` | The new marker is in place, but an old one could not be deleted. Cron keeps both units. |
| `Left db/kiln-<stamp>.good in place: a directory, not a regular file` | `%{marker: "db/kiln-<stamp>.good", reason: {:not_regular, type}}` | Something other than a regular file has an old marker's name. The app removes only regular files. |
| `Couldn't list db/ to remove old last-good markers (<reason>)` | none | The new marker is in place; old ones stay until the next sync. |
| `Backup last-good marker sync skipped: couldn't read the node heartbeats (<message>)` | none | A scheduled run couldn't tell which nodes report a directory id, so it synced nothing. |
| `Couldn't queue the last-good marker sync for backup directory <id> (<reason>)` | none | A scheduled run couldn't queue the sync for that directory; the next slot tries again. |
| `Backup last-good marker sync for backup directory <id> gave up: no node with that directory picked it up` | none | No running node reads that directory id, or the one that does doesn't run its queue; see **Several nodes** above. A node that has just stopped can cause it: its id counts until its last heartbeat is 10 minutes old. |
| `Backup last-good marker sync: the id read of the backup directory <dir> took more than <ms> ms (a hung mount?). Giving up for this slot; the id read is left running.` (or `the marker sync of`) | none (emits `[:kiln_cms, :backups, :marker_sync, :timeout]` instead) | The directory didn't answer in time, so the job gave up for this slot and left the task running ([The marker sync on a hung backup directory](#the-marker-sync-on-a-hung-backup-directory-3079)). |
| `Backup last-good marker sync didn't start the id read of <dir>: 2 earlier ones it gave up on are still running (a hung mount?)` (or `the marker sync of`) | none | Two tasks the job gave up on are still stuck, so this one started none ([same section](#the-marker-sync-on-a-hung-backup-directory-3079)). |

### The hold markers

`kiln-<stamp>.hold` tells `backup.sh prune` which backups the in-app
schedules' keep settings hold (rules 5 to 8 above), and which rule 1 keeps
because their set has an origin this release doesn't know or is held before
an editor operation, so cron keeps them too.
Cron has no schedules or holds to work that out from; the app writes the answer to
disk, as it does for the [last-good marker](#the-last-good-marker). You don't
create these markers. A deployment has none when no schedule sets **Keep the
newest** or **Keep for (days)** and neither of those two kinds of set is on
disk.

What it is:

- **An empty file in the component's own directory**, like `.good`: it pins
  only that component of that stamp. `db/kiln-20261107-031700.hold` keeps that
  dump and its sidecar from `backup.sh prune`, never the media of the same
  stamp.
- **Only its presence counts.** An entry of that exact name of any kind keeps
  the unit; its contents are never read.
- **One per held unit**, so a directory can have many: every unit a keep
  count holds, and every unit kept on a number of days other than
  `BACKUP_KEEP_DAYS` (a schedule's own **Keep for (days)**, or a floor raised
  above `BACKUP_KEEP_DAYS`), until that age passes. A recovery point the
  schedules hold gets one too. Which units are held follows from the
  schedules and the backups on disk, not from whether a backup has already
  passed `BACKUP_KEEP_DAYS`, so a hold is in place before cron would delete
  the backup, not 15 minutes after.
- **One per unit of a foreign set**, whatever the schedules say: a unit
  whose History row says a rescan found it on a destination (#3838), or has an
  origin this release doesn't know (#2225), which this one never prunes. Cron can't read History,
  so the hold is what keeps it there after a rollback and during a rolling
  deploy. History badges such a unit **Kept by a schedule** like any other
  held one, though no schedule chose it.
- **One per unit of a backup held before an editor operation** (#2228),
  until the hold ends. History shows that hold's own badge instead of
  **Kept by a schedule**.
- **Only for a backup that still has its data.** A unit with nothing left
  but its `.sha256` sidecar gets no hold, and a hold it had is removed.

When the app writes and removes them: wherever it moves the `.good` markers
(after every successful in-app backup, before every in-app prune deletes
anything, and every 15 minutes from `KilnCMS.Backups.MarkerSyncWorker`), and
also right after a schedule is created, changed or deleted, which queues one
run of that job so the holds follow the new keep settings at once. A hold
before an editor operation queues one the same way when it starts to keep its
backup and when it ends. Every new
hold is written first and only then are holds no longer needed removed, so a
cron prune in between keeps too much, never too little. Only regular files
are removed. The app never reads a `.hold` back as a keep rule.

A `.hold` the app no longer needs but can't remove (a permission error, a
busy file, or a directory of that name) keeps its backup: an in-app prune
leaves that backup in place for the pass (#3004), logs "Retention kept db
backup 20261101-030000: its stale hold marker db/kiln-20261101-030000.hold
couldn't be removed (…)", adds a `prune` line at warning level to the run's
log, and shows a "Retention stopped part-way …: a stale hold marker it
couldn't remove kept …" line on **Backups** and **Home**
([When retention is skipped or stops](#when-retention-is-skipped-or-stops)).
A hold found still in place right before the delete keeps its backup the
same way ("Retention kept … its hold marker … was still there right before
the delete"). Remove the entry by hand (or fix its permissions); the next
in-app backup prunes the backup and clears the line. `backup.sh prune` never removes a
hold and keeps every backup that has one, so it keeps that backup too.

**Turn it on.** Replace the host's copy of `scripts/backup.sh` (the one your
cron line runs) with this release's before any schedule keeps backups past
`BACKUP_KEEP_DAYS`. An older copy ignores `.hold` and deletes those backups
once they are older than `BACKUP_KEEP_DAYS`. Then, on the host:

```bash
ls -1 /var/backups/kiln/db/
# kiln-20261101-030000.hold
# kiln-20261107-030000.good
# kiln-20261107-030000.hold
# kiln-db-20261101-030000.dump
# kiln-db-20261101-030000.sha256
# kiln-db-20261107-030000.dump
# kiln-db-20261107-030000.sha256
```

Here a daily database schedule keeping its newest two holds both dumps, and
the newer one is also the last good backup.

Things to know:

- **When the schedules or the holds before an editor operation can't be
  read**, the in-app prune deletes nothing
  ([When retention is skipped or stops](#when-retention-is-skipped-or-stops)),
  and the marker sync still moves the `.good` markers but leaves every hold
  as it is: a hold too many keeps a backup a while longer, one too few lets
  cron delete what a schedule keeps.
- **With `KILN_BACKUP_MARKER_SYNC_CRON=false`**, holds move only when an
  in-app backup succeeds or prunes; neither a schedule change nor a hold
  before an editor operation queues a sync.
- **A schedule change made while a marker sync is running** queues one more
  sync, which waits for the running one to release the backup lock and then
  reads the change (#2932). One already queued absorbs the change.
- **A schedule change made while an in-app backup runs** reaches the holds
  when that backup releases the backup lock, whether it succeeded or failed
  (#2985). The sync the change queued finds the lock taken, writes nothing,
  and tries again every two minutes until the backup is done, and so do the
  syncs it queues for other hosts' backup directories. It gives up after
  three hours with a warning in the log; the next 15-minute slot then syncs
  the markers. While it waits it stands in for the 15-minute slots, which
  queue nothing of their own. A 15-minute sync that was not queued by a
  change doesn't wait: while a backup runs it skips the slot, since the
  backup syncs the markers itself when it succeeds.
- **History shows them**: a row whose backup a `.hold` names has a **Kept by
  a schedule: Database** or **Kept by a schedule: Media** badge
  ([Backup history](#backup-history-2217)).
- **Don't delete a `.hold` by hand** while the app keeps them in step: until
  the next sync, cron can delete the backup it named.
- **Rolling back to 1.9.x** ignores the schedules and their keep settings:
  its in-app prune deletes by `BACKUP_KEEP_DAYS` alone, and deletes `.hold`
  files as strays once they are older than `BACKUP_KEEP_DAYS`. 1.9.x has no
  scheduled sync, so on a deployment that takes no in-app backups the holds
  stay, and a `backup.sh` from this release keeps those backups until you
  remove them: `rm /var/backups/kiln/db/kiln-*.hold /var/backups/kiln/media/kiln-*.hold`.
- **An older `backup.sh` is caught after the fact.** Nothing on the host
  tells the app which copy of the script cron runs. The Schedule tab's keep
  settings always say the script must be this release's, and its preview
  asks you to replace it when host cron backed up here in the last eight
  days
  ([Set how long a schedule keeps its backups](#set-how-long-a-schedule-keeps-its-backups)).
  Once an older copy has deleted a held backup, the next marker sync reports
  it ([When a backup a schedule keeps is deleted outside the app](#when-a-backup-a-schedule-keeps-is-deleted-outside-the-app)).

**When a hold can't be moved.** The backup, prune or sync succeeds or fails
on its own terms. Each of these logs a warning, and all but the listing one
emit `[:kiln_cms, :backups, :hold, :failed]` with measurements `%{count: 1}`:

| Server log | Telemetry metadata | Meaning |
|---|---|---|
| `Backup hold markers not updated: couldn't read the backup schedules (<error>)` | `%{reason: reason}` | After an in-app backup or in a marker sync: the schedules couldn't be read (or the policy was invalid). It reads `couldn't read the backups held before an editor operation (<error>)` when those holds couldn't be read. The `.good` markers moved; every hold was left as it is. |
| `Backup hold marker db/kiln-<stamp>.hold couldn't be written (<reason>); backup.sh prune may delete that backup` | `%{kind: :db, stamp: stamp, reason: posix}` | A new hold couldn't be created. `:eacces` is a permission problem on the directory. |
| `Couldn't remove old hold marker db/kiln-<stamp>.hold (<reason>)` | `%{marker: "db/kiln-<stamp>.hold", reason: {:remove, posix}}` | A hold no longer needed couldn't be deleted. Cron keeps that backup until it is removed. |
| `Left db/kiln-<stamp>.hold in place: a directory, not a regular file` | `%{marker: "db/kiln-<stamp>.hold", reason: {:not_regular, type}}` | Something other than a regular file has the name. The app removes only regular files. |
| `Couldn't list db/ to remove old hold markers (<reason>)` | none | New holds are in place; old ones stay until the next sync. |

Why a third marker rather than reusing `.good`, and what was traded:
[ADR 0062](decisions/0062-a-schedules-keep-holds-reach-backup-sh-through-a-third-presence-only-marker.md).

### When a backup a schedule keeps is deleted outside the app

A host whose `scripts/backup.sh` is older than the hold markers ignores
them, so its cron prune deletes backups a schedule keeps once they are older
than `BACKUP_KEEP_DAYS`. The app can't stop that, but it notices at the next
marker sync (after an in-app backup, before an in-app prune, every 15
minutes, and after a schedule change) and tells you (#2931).

What counts: a backup with a `.hold` whose data file is gone, either
entirely or leaving only its `.sha256` sidecar (what the `find`-based prune
of 1.8 and older leaves), and that the app didn't delete itself. A backup
still being written (it has a `.work/<stamp>/` directory, or its run is
`Running`) and one whose History row records the app pruning it here are
never reported. The report comes once, when the sync removes the stale
`.hold`; a `.hold` the app can't remove (a directory, say) is never
reported. When History can't be read, the sync reports nothing and looks
again next time. A backup [held before an editor operation](#backups-held-before-an-editor-operation)
has a `.hold` too, so it is reported too: the warning says "a backup a
schedule or an editor operation keeps" for either.

What you see:

- **Backups page:** a yellow warning under the headline, one sentence per
  backup directory: "On 2026-11-16 03:30 UTC, a backup a schedule or an editor operation keeps was
  deleted outside the app: Database backup of 2026-07-01 03:17 UTC." (or "…,
  3 backups a schedule or an editor operation keeps were deleted outside the app: …", naming up to
  ten, then "and N more"), followed by "This usually means the host's
  scripts/backup.sh is older than this release and ignores .hold markers.
  Replace it with this release's copy." and an **About the hold markers**
  link. The date at the start is when the sync found it. It doesn't turn the
  headline red: the backups themselves still run.
- **Schedule tab:** the same warning in the box above the schedule list.
- **Not on Home.**
- **Server log**, at warning level: "1 backup(s) a schedule or an editor operation keeps were
  deleted outside the app although their .hold markers kept them: db backup
  20260701-031700. The host's scripts/backup.sh is probably older than this
  release and ignores .hold markers".
- **Telemetry:** `[:kiln_cms, :backups, :hold, :deleted_outside]`, measurements
  `%{count: n}`, metadata `%{dir: dir, scope: :local, units: [%{stamp: stamp, kind: :db | :media}]}`,
  counted as `kiln_cms_backups_hold_deleted_outside_count` when the metrics
  exporter is on ([observability.md](observability.md#backups)).

The warning stays for eight days after the latest detection. A second
detection in the same directory within those eight days joins the first:
the list grows (a backup already listed isn't counted twice), and the date
moves to the newest. There is no dismiss button.

To fix it, as whoever runs the host:

1. Find the cron line that runs `backup.sh` (`/etc/cron.d/kiln-backup` in
   the example at the top of this guide) and note the script's path.
2. Replace that file with `scripts/backup.sh` from this release, on every
   host whose cron prunes this backup directory.
3. Check that the copy knows the holds: `grep -c is_held scripts/backup.sh`
   prints a number above 0 (any copy from 1.10.0 on). An older copy prints
   `0`.
4. List the directory after the next cron run: every `kiln-<stamp>.hold`
   still has its `kiln-db-<stamp>.dump` (or media archive) beside it.

The deleted backups don't come back. If you need one, copy it back from an
off-site destination that still has it, with its `.sha256` file.

### What the cron prune cannot see

`backup.sh` has no database, so it sees some of the rules above only partly:

- **It knows the newest verified backup only through the last-good marker.**
  It keeps the unit the app marked with `kiln-<stamp>.good`, so when the newest
  complete set on disk came from a run that failed (for example its off-site
  copy was refused), cron keeps both that set and the older verified one. This
  holds only while the app keeps the marker in step: a host whose copy of
  `backup.sh` predates the marker, an app that can't see the backup directory
  or has the scheduled sync turned off (and takes no in-app backups), a backup
  the app has not yet imported, and a marker deleted by hand all leave cron
  keeping the
  newest complete set alone, and deleting the verified one once it is past
  `BACKUP_KEEP_DAYS` ([The last-good marker](#the-last-good-marker)).
- **It knows what the schedules keep only through the hold markers.** It
  keeps every unit with a `kiln-<stamp>.hold` in its own directory (a unit
  of a set whose origin this release doesn't know, or that is held before an
  editor operation, has one too), and otherwise ages by `BACKUP_KEEP_DAYS`. Where a schedule keeps its own
  backups for fewer days than `BACKUP_KEEP_DAYS`, cron keeps them longer than
  the app does, never shorter. A host whose copy of `backup.sh` predates the
  hold marker deletes what a schedule keeps past `BACKUP_KEEP_DAYS`
  ([The hold markers](#the-hold-markers)).
- **It cannot see an in-app backup that is `Running`.** It relies on that
  backup's `.work/<stamp>/` directory and `.partial` files instead.

It never deletes strays, other than a file kept after a refusal, and never
deletes a `.keep`, `.good` or `.hold` marker.

### When retention is skipped or stops

Retention fails closed: when it cannot see everything its rules need, it deletes
nothing. The backup itself is not affected either way; it succeeds or fails on
its own files and off-site copy.

**In the app**, retention is skipped when importing cron's backups into History
fails, when `db/`, `media/` or `.work/` cannot be listed, when a file in them
cannot be read, or when History cannot be read. It writes an error to the
server log ("Backup retention skipped: …; nothing was deleted"), emits the
`[:kiln_cms, :backups, :retention, :skipped]` telemetry event (measurements
`%{count: 1}`, metadata `%{scope: :local, reason: reason}`), and adds a
`prune` line at error level to the run's log in the database:

```text
Retention skipped: couldn't read the backup history (Ash.Error.Forbidden); nothing was deleted
```

Other reasons in the same place: `couldn't import cron-made backups into the
backup history (…)`, `couldn't list media/ in the backup directory (…)`,
`couldn't read <file> (…)`, `couldn't read the backup schedules (…)`,
`couldn't read the backups held before an editor operation (…)`, and `the
retention policy is invalid (BACKUP_KEEP_DAYS must be a whole number of days,
1 or more)`. The schedules and the holds are read as the backup system actor,
and a refused read is an error, never "no schedules" or "no holds": a prune
that missed a schedule's keep count or a hold would delete what it keeps.

Right before each unit goes, the app looks again: a unit that has gained a
`.work/<stamp>/` directory, a recovery-point marker or a hold before an
editor operation, whose run is now `Running`, or whose holds or run cannot be
read is left in place. A file that cannot be removed stops that unit,
so its sidecar stays. If the deleting itself breaks off, the run's log reads
"Retention removed 2 file(s) from 1 backup(s), then stopped: …", the server log
has the error, and `[:kiln_cms, :backups, :retention, :stopped]` is emitted
(measurements `%{count: 1, deleted: n}`, metadata `%{scope: :local, reason: reason}`).
The files already removed are still
marked `pruned` in History. A normal sweep logs "Retention removed N file(s)
from M backup(s)".

Retention on a stored destination emits the same two events, with metadata
`%{scope: :destination, destination: "dest:<id>", reason: reason}`
([Retention on a destination](#retention-on-a-destination)). It is skipped when
the destination can't be listed. That includes a file with a backup's name
whose size a WebDAV or S3 server doesn't tell, and, on a server directory,
SFTP or WebDAV, a link or a folder with such a name (#3838): move it away,
and the next backup prunes there again. Until #2487 they
were local only; a handler that should count only the local directory
matches on `scope: :local`. With the metrics exporter on, they are counted
as `kiln_cms_backups_retention_skipped_count` and
`kiln_cms_backups_retention_stopped_count`, labeled `scope`
([observability.md](observability.md#backups)).

**Where it shows.** A skipped or stopped retention leaves every backup
`Succeeded`, so it would otherwise be found only in the run's log, after the
disk fills. Each place where it happened (this backup directory, or a stored
destination) adds a line to the headline of the **Backups** page, which
turns red, and raises the red backup strip on **Home** for platform admins,
with the same line:

- "Retention was skipped on the backup of 2026-11-16 02:00 UTC: couldn't
  read the backup history (Ash.Error.Forbidden). Nothing was deleted, so
  local backups will build up until this is fixed."
- "Retention stopped part-way on the backup of 2026-11-16 02:00 UTC: … What
  it hadn't reached stays until this is fixed."
- "Retention on NAS was skipped on the backup of 2026-11-16 02:00 UTC: …
  Nothing was deleted there, so backups will build up there until this is
  fixed." (and "Retention on NAS stopped part-way …")
- "The host's backup.sh prune was skipped on 2026-11-18 03:17 UTC: could
  not list /var/backups/kiln/.work. Nothing was deleted, so local backups
  will build up until this is fixed." (and "The host's backup.sh prune on
  … kept what it couldn't check or delete: …"), for the cron prune; see
  **In cron** below.

The date is the backup whose prune it was (for a cron prune, when it ran).
The reason is the run log's (or the cron log's), in English whatever the
interface language. When more than one backup
directory has a line (a cluster whose nodes back up to their own disks),
each local line ends with "(backup directory 3f2a9c1e)", the first eight
characters of the directory's `.kiln-dir-id`. On the Backups page the lines
are followed by a **Why retention skips** link to this section.

A line goes away:

- **Local:** after the next in-app backup whose retention runs cleanly in
  that directory. Nothing else clears it: a cron prune, a marker sync, or a
  retention dry run from the console doesn't. A cron prune's line is its
  own: it goes after the next clean `backup.sh prune` in that directory has
  been read (within 15 minutes), or once the status file is gone or older
  than eight days, and an in-app pass doesn't clear it. It is also left out while no
  live node (a backup heartbeat in the last day, or the node reading the
  status) reports that directory's id, so a directory nobody backs up to any
  more doesn't keep the alarm on. A directory without an id is always
  shown.
- **Destination:** after a clean pass there, or when retention there is
  off: its **Delete its old backups (retention)** box unticked, or an
  adapter that can't list and delete. It is left out at once when the
  destination is disabled or deleted.

If the status can't read the heartbeats or the destinations to decide that,
the lines are shown anyway. If it can't read the warnings themselves, it
shows none. Either failure emits
`[:kiln_cms, :backups, :status, :notices_unreadable]` (measurements
`%{count: 1}`, metadata `error`, the error's module) and logs "Backup status
may leave out a retention or held-backup notice: a read failed (…)" at most
once every 15 minutes. Recording a warning never changes a backup's outcome:
when the write fails, the run's log and the events above still say it, and
the server logs "Backup notice not recorded (retention): …" with
`[:kiln_cms, :backups, :notice, :failed]` (metadata `kind`).

To clear the warning, as a platform admin:

1. Read the reason in the line. It names what retention couldn't do, and
   the list above says what each reason means.
2. Fix it: restore the database grant, the directory permissions, or the
   `BACKUP_KEEP_DAYS` value it names; for a destination, see
   [Retention on a destination](#retention-on-a-destination).
3. On **Backups**, click **Back up now** (or wait for the next scheduled
   backup). When it succeeds, the line is gone from the Backups page and
   Home. If it comes back, retention failed again: the line names the new
   backup's date.

Why these warnings are stored as their own rows rather than read from the
run's log or the security log:
[ADR 0066](decisions/0066-an-operator-facing-backup-problem-is-a-notice-row-not-a-run-log-line-or-a-security-event.md).

**In cron**, `backup.sh prune` prints a `warning:` line on stderr, deletes
nothing and exits 0 (so `backup.sh all` still succeeds) when `db/`, `media/` or
`.work` exists but cannot be listed, or when this host's `date` supports neither
GNU `date -d @N` nor BSD `date -r N`. A unit whose `.partial` files it cannot
look for is kept, and a file it cannot remove stops that unit. No ping or exit
code reports these. Since #3003 every prune (and `all`, which prunes) also
leaves `$BACKUP_DIR/.kiln-prune-status.json`, written whole (a temporary file
renamed into place):

```json
{"version": 1, "at": "2026-11-18T03:17:09Z", "outcome": "skipped", "reason": "could not list /var/backups/kiln/.work", "warnings": 1}
```

`outcome` is `ok`, `skipped` (nothing was pruned, for the reasons above) or
`partial` (it ran but warned: `reason` is the first warning, cut to 1000
bytes, and `warnings` how many there were). A prune stopped part-way (a
signal, or a command that failed) writes `skipped` with `prune stopped (exit N)`, `N` being the exit status.
It holds no secret, only paths in `BACKUP_DIR`. The app's
marker sync (`KilnCMS.Backups.MarkerSyncWorker`, every 15 minutes) reads it on
each node's own backup directory and shows `skipped` and `partial` as a line on
**Backups** and **Home** (above), dated by the prune, until a clean prune's
`ok` is read. It never reads the file while a page loads. A file it can't
use (not that JSON, larger than 4 KB, or dated more than five minutes
ahead of the node's clock) is
ignored with a warning in the server log ("Ignored …/.kiln-prune-status.json:
…") and leaves the line as it was. A file older than eight days, or no file
at all, clears the line: cron is no longer reporting on that directory, and
the backup's own staleness alarm covers a cron that stopped (an old file is
also logged at info level). A host whose `backup.sh` predates #3003 writes
no file, and nothing is shown for it. To clear a line by hand once the
problem is fixed, run `scripts/backup.sh prune` on the host (its `ok` is read
within 15 minutes), or delete `$BACKUP_DIR/.kiln-prune-status.json` on a
host that no longer prunes with cron. The app's own prune writes no such file: it records its
outcome directly, as its own line, so neither prune clears the other's. A
`.kiln-prune-status.json.<pid>-<random>.tmp` left by a prune stopped between
its write and its rename is removed by the next prune once it is an hour old.

## In-app backups (#484)

> From a shell, `bin/backup` lists, starts and re-checks these backups, and
> checks one before a restore: see
> [Backups from the command line](backup-cli.md).

The console has a **Backups** page (`/editor/backups`, platform admins only:
a backup covers every site on the deployment, so a site admin cannot open it)
showing when
the database and the media were last backed up, how big the last backup was,
which files it produced and whether each verified — plus a **Back up now**
button. For platform admins, the overview grid grows a red strip when either
component's last good backup is older than `BACKUP_STALE_AFTER_HOURS`
(default 36, or the threshold an
[in-app schedule](#how-a-schedule-sets-the-alarm-threshold) sets), when its
last attempt failed, when one has been backed up and
the other never has, when the last backup reached only some of its
destinations, or when retention was skipped or stopped part-way
([When retention is skipped or stops](#when-retention-is-skipped-or-stops)); a neutral "Backups aren't set up yet" strip when neither
ever has ([Check the last backup of each component](#check-the-last-backup-of-each-component)).
That strip's first link, **Set up backups**, opens the setup page
([Set up backups](#set-up-backups)).

#### Where backups stand, on the Overview page

Both strips also say where backups stand, in three short facts under their
headline (part of #2231):

- **the schedule**: "Next backup in 3 hours" when every part of this server
  (database, and media when it is backed up) has an enabled schedule that
  can run here; "Next backup in 3 hours; media isn't scheduled here" when
  only some have; "The in-app schedule isn't running here" when a schedule
  is enabled but the scheduler is off or backups can't run on this server;
  "No in-app schedule (host cron, if set up)" when there is none; "The backup
  schedules couldn't be read" when this server couldn't read them from the
  database. Until it can, the alarm uses `BACKUP_STALE_AFTER_HOURS` instead of
  a schedule's threshold. Check that this server reaches its database, and look
  in its log for "Backup status ignores the in-app schedules: they could not be
  read (…)", which names the kind of error and is written at most every 15
  minutes on each server;
- **the last verified backup**: "Last verified backup 2 days ago", taken
  from the part backed up longest ago, so it never looks fresher than the
  weaker of the two; or "No verified backup yet" / "No verified media backup
  yet";
- **the off-site copy** of the last backup that had destinations: "Copied
  off-site to 2 destinations", "Copied off-site to 1 of 2 destinations",
  "Not copied off-site", or "No off-site copy recorded".

A fact that needs fixing is marked with a warning icon. When it is the
off-site one, the strip adds a **Check off-site destinations** link to the
**Destinations** tab, beside **Open Backups** (and **Open the schedule**,
when there is one).

While nothing is wrong there is still no strip. Instead one quiet line sits
under the grid: "Backups · Next backup in 5 hours · Last verified backup 3
hours ago · Copied off-site to 2 destinations · Open Backups →". It has no
border or background, on purpose: a box that is always green is one nobody
reads, and the red strip only stands out because the page is otherwise quiet.

While the setup page wouldn't yet say the backups are protected (a part of
this server isn't on a schedule, there is no off-site destination, or the
one there is hasn't passed its Test), the quiet line also links to it:
**Finish setting up backups →** (see [Set up backups](#set-up-backups)).
Encryption being off doesn't bring the link back: it is recommended, not
part of being protected. **Not now** on the off-site step isn't remembered,
so a server that keeps its backups on this machine only keeps the link. If
the check takes more than 5 seconds (it reads the backup directory again, as
the setup page does) or fails, the line shows without the link (#3847).

Like the strips, the facts and the quiet line are for platform admins only.
They give counts and times, never a destination's name, its rclone remote or
a path on the server, so they show the same whether or not the console
shares an origin with the sites
([While the console shares an origin](#while-the-console-shares-an-origin)).

### Set up backups

The setup page (`/editor/backups/setup`, part of #2231) takes a new
deployment from "nothing is backed up" to a scheduled, off-site, verified
backup in five steps: **Schedule**, **Off-site copy**, **Test**,
**Encryption** and **First backup**. All but **Encryption** are shortcuts to
what the Backups tabs already do, so everything they set up can be changed
there afterwards. **Encryption** (#3824) is recommended, not required: it
helps you make a key and says which environment variable to set. Like the
rest of the Backups pages it is for platform admins only; anyone else is
sent to the access-denied page.

**Where to find it.** The page is not a tab. Three places link to it:

- the **Backups** tab (`/editor/backups`), which shows a **Backups aren't set
  up yet** banner with a **Set up backups** button while in-app backups are
  on (`BACKUP_ENABLED` not `false`), no schedule is enabled, and no part of
  this server (database or media) has a good backup from the last 8 days,
  cron's included. The banner goes away once a schedule is enabled or a
  backup succeeds; it is not shown while the schedules can't be read;
- the overview's "Backups aren't set up yet" strip, shown to platform admins
  when no backup of any part has ever been recorded: its **Set up backups**
  link;
- the overview's quiet backup line, while backups run but setup isn't
  finished: its **Finish setting up backups** link.

You can also open `/editor/backups/setup` directly at any time, including
after setup is done.

**Nothing about setup is stored.** Each time the page opens, and after each
thing you do on it, it works out every step's state from the server: the
schedules, the destinations and their last Test, whether
`BACKUP_RCLONE_REMOTE` is set, whether this node encrypts its backups, and
the backups on record (the same status the Backups tab reads). A reload, a
restart or another admin sees the same steps. The only choices it keeps are
in the address: `?step=<step>` (which step's panel is open) and `?offsite=later` (**Not now** on the off-site
step). **Skip setup** goes to the Backups tab, which keeps its banner until
there is a schedule or a recent backup.

**Before you start:** a platform admin account, and `KILN_CONSOLE_HOST` set or
a single organization (otherwise the presets, adding and testing
destinations, generating a backup key and **Back up now** are off; see
[While the console shares an origin](#while-the-console-shares-an-origin)).

1. On **Backups**, click **Set up backups**. The page is headed **Set up
   backups**. Under the heading, a row of the five steps shows each one as
   **Done**, **Next**, **To do**, **Skipped** or, for Encryption while it is
   off, **Recommended**. A line above it reads "Step 1 of 5: Schedule" (the
   first step not done; Encryption is never that step). The panel below is
   the current step's; click any step to look at its panel instead.
2. **Schedule.** The panel reads "Nothing backs this server up on a
   schedule yet. Pick one:" and offers two presets, both in the deployment's
   default time zone (`Etc/UTC` unless
   `config :kiln_cms, KilnCMS.Events, time_zone: …` sets another), starting
   today:

   | Preset | What it adds |
   |---|---|
   | **Daily, database and files** (**Daily** when there is no media directory) | One schedule: everything this server backs up, every day at 03:00, each backup kept 14 days. |
   | **Database daily, files weekly** (only when there is a media directory, `MEDIA_DIR`) | Two schedules: the database every day at 03:00, kept 14 days; the media every week at 04:00, on today's weekday, kept 28 days. |

   Click one. The page flashes "Schedule added." and the schedules are on the
   Schedule tab like any other (each recorded in the security log as **Backup
   schedule created**). The step is done once every part of this server is
   on an enabled schedule that can run here: the panel then reads "Backups
   are scheduled. Next: in 16 hours." with **Open the schedule**.
   - For a different cadence, click **Customize on the Schedule tab** and
     add one there ([Schedule backups in the app](#schedule-backups-in-the-app)).
   - If host cron backs this server up, click **I use host cron**. It writes
     nothing: it explains that `scripts/backup.sh` runs from the host's
     crontab, and the step is done once a cron backup of every part of this
     server has been imported in the last 8 days ("Host cron backed up every
     part of this server in the last 8 days."). **Check again** reads the
     steps again.
3. **Off-site copy.** The panel reads "Backups are kept on this server only
   so far. Add somewhere they are copied after each backup:" and has one
   button per kind of destination this server offers (the same list as the
   Destinations tab's **Add a destination**: **Rclone remote**,
   **S3-compatible storage**, **SFTP server**, **WebDAV server**, **Directory
   on this server** where `BACKUP_LOCAL_DESTINATION_ROOTS` allows it, and a
   plugin's kinds). Click one: the **Destinations** tab opens with that
   kind's form, and a note at the top, "You came here from backup setup. …",
   with **Back to setup**. Fill it in and click **Save destination**
   ([Send backups to several destinations](#send-backups-to-several-destinations)).
   Saved with **Enabled** ticked, you are taken back to the setup page; the
   step reads "Backups are copied to:" and the destination's name.
   - **An SFTP server** is saved disabled until its host key is trusted
     ([Back up to an SFTP server](#back-up-to-an-sftp-server)), so you stay
     on the Destinations tab: choose **Check host key**, **Trust this key**,
     then **Enable**, which takes you back to setup. Until then the step
     reads "An SFTP destination is waiting for its host key: check and trust
     it on the Destinations tab, then enable it." with **Open Destinations**.
   - **With `BACKUP_RCLONE_REMOTE` set** the step is already done:
     "BACKUP_RCLONE_REMOTE is set: every backup is copied there."
   - **Not now (keep backups on this server only)** skips this step and the
     Test step. The panel warns "Backups stay on this server only. A failed
     disk or a lost server takes them with it.", with **Add an off-site
     destination after all**. The choice is only in the address
     (`?offsite=later`): open setup again from the banner or the overview
     and the step is offered again.
4. **Test.** Each enabled destination has a row with its last result
   ("Not tested yet", "Passed 2026-12-11 10:42 UTC", "Failed: …") and a
   **Test** button, which runs the same check as the Destinations tab's
   Test and reads **Testing…** meanwhile. "NAS: the test passed (on
   kiln@node1)." marks the step done ("A destination passed its test.").
   One passed Test is enough, whenever it was run, and with several
   enabled destinations one passing is enough. `BACKUP_RCLONE_REMOTE`
   counts as tested without one ("BACKUP_RCLONE_REMOTE needs no test here:
   every backup is copied to it. You can test it on the Destinations
   tab.").
5. **Encryption** (recommended). The page goes from Test straight to First
   backup, so click **Encryption** in the row of steps to open it. Do it
   before the first backup if you want that one encrypted: nothing
   re-encrypts a backup later. The step makes a key and says what to set;
   you set it on the server and restart
   ([Make a backup key on the setup page](#make-a-backup-key-on-the-setup-page)).
   It reads **Done** once the node serving the page runs with a key or a
   recipient, and shows the mode and each key's short id. It can't see your
   other nodes, and every node needs the same setting. You can leave it at
   **Recommended**: it holds nothing up.
6. **First backup.** Click **Back up now**. It is the Backups tab's
   **Back up now**: the same lock and queue, recorded the same way. The page
   flashes "Backup started — this page updates when it finishes." and shows
   "A backup is running. This page updates when it finishes." You can leave
   the page; the backup carries on. The step is done once every part of
   this server has a verified good backup, listed as "Database: 2026-12-11
   03:00 UTC".

When every step is done and the **Backups** tab shows no alarm, the page
says "Backups are set up: on a schedule, with an off-site destination and a
verified backup." With the off-site steps skipped it says "Backups are set
up on this server only: scheduled and verified, but not copied off-site."
While encryption is off, either one adds "They aren't encrypted: encrypting
them is recommended." with a link to the **Encryption** step. The page never
says either while the Backups tab's status is red (a
component stale or failed, an off-site copy that failed, a destination no
backup has reached lately, or retention skipped or stopped): it says
"Every step is done, but the Backups tab reports a problem." with **See
what's wrong** instead.

**While the console shares an origin** (`KILN_CONSOLE_HOST` unset and more
than one organization), the page shows the shared-origin notice ("On this
page, the schedule presets, adding and testing destinations, generating a
backup key, and Back up now are off. What is already set up keeps
running."). The preset, **Test**, **Generate a key here** and **Back up
now** buttons are disabled, the off-site step has no add buttons,
and a click that gets through is refused with the same flash as the other
Backups pages. The check is made again at each click. **Check a
recipient** still works: a recipient is public, and nothing is stored.

**With the in-app scheduler off** (`KILN_BACKUP_SCHEDULER_CRON=false`,
[The scheduler job](#the-scheduler-job)), a schedule can't run on this server,
so the Schedule step stays open after a preset is added, reading "A schedule
is on, but the in-app scheduler is off on this server
(KILN_BACKUP_SCHEDULER_CRON), so it doesn't run. Turn the scheduler on, or
back up with host cron." Back up with host cron or turn the scheduler on.

**What can go wrong:**

| Message | Meaning |
|---|---|
| "Couldn't read where backups stand. Reload the page to try again." | The page's first read didn't answer within 5 seconds, or failed. It reads the backup directory's `manifest.json`, so a backup directory on a mount that hangs is the usual cause. |
| "A backup schedule is already on, so the preset wasn't added. Change it on the Schedule tab." | A schedule was enabled since the page opened (another tab, another admin). Presets only add to a server with none enabled. |
| "The database schedule was added and kept, but the files schedule wasn't (…). Add the files schedule on the Schedule tab." | **Database daily, files weekly** added its first schedule and the second was refused. Nothing is rolled back. |
| "Only a platform admin can change backup schedules." | The schedule's policy refused the write. |
| "That's off while the console shares its address with your organizations' sites. …" | See **While the console shares an origin** above. |
| "A schedule is on, but it can't run here: …" | An enabled schedule exists, but backups can't run on this deployment; the reason follows. |
| "Not every part of this server is scheduled yet: Media." | The enabled schedules leave a part uncovered. Add one for it on the Schedule tab. |
| "Couldn't check whether host cron backs this server up. Check again in a moment." | The read of cron's imported runs failed. The step is not counted done on a guess. |
| "Every destination is disabled. Enable one on the Destinations tab." | Stored destinations exist but none is enabled. |
| "NAS: the test failed (on kiln@node1): …" | The node serving the page couldn't write, read back or delete the test file at the destination; the reason follows. Fix the destination on the Destinations tab and test again. |
| "The test didn't finish. Try again." | The Test crashed before answering. |
| "The last backup failed." | The newest backup failed. **See why on Backups** opens the Backups tab with the error. |
| **Back up now** grayed out | A backup is running, backups can't run on this deployment, or the console shares an origin. |

### It reports on cron's backups too

The panel reads `$BACKUP_DIR/manifest.json`, and **`backup.sh all` writes it**.
That is the whole design: cron remains the canonical path, and a panel that
only knew about app-triggered runs would show "never" on precisely the
deployments that are backing up correctly.

A failed run overwrites the manifest with `"ok": false` and the error, rather
than leaving the last successful one on screen — "is my data safe right now"
is the question the page is being asked, and the previous backup does not
answer it.

### Check the last backup of each component

A backup can cover only the database or only the media
([Back up only the database or only the media](#back-up-only-the-database-or-only-the-media)),
so the manifest, which describes the last backup, can't say how each is doing
on its own: a database-only backup would hide the media's state. The status is
therefore worked out per component, from History and the manifest together.
Platform admins only, like the rest of the page.

1. Open **Backups** (`/editor/backups`). The status panel has one line per
   component this deployment backs up: **Database**, and **Media** when there
   is a media directory (`MEDIA_DIR`).
2. Each line names the component and reads one of (for example "Database:
   Backed up 3 hours ago"):
   - "Backed up 3 hours ago": its last good backup is newer than
     `BACKUP_STALE_AFTER_HOURS`, or than the threshold an in-app schedule
     sets for it
     ([How a schedule sets the alarm threshold](#how-a-schedule-sets-the-alarm-threshold)).
     The **Alarm thresholds** section shows each component's threshold and
     where it came from.
   - "Last backup was 2 days ago": its last good backup is older than that.
   - "The last backup failed": the newest attempt that covered it failed.
   - "No backup has ever been recorded": neither History nor the manifest has
     one.
3. The panel's border and icon turn to the alarm when any line is failed or
   stale: a fresh database backup does not make stale media fine. A
   partly off-site backup, a destination no backup has reached lately and
   a retention warning add lines of their own and turn it too
   ([When a backup reaches only some destinations](#when-a-backup-reaches-only-some-destinations),
   [Check that each destination is still reached](#check-that-each-destination-is-still-reached),
   [When retention is skipped or stops](#when-retention-is-skipped-or-stops)). The file
   list and the **Last run failed** box below still describe the manifest,
   the last backup, whatever it covered.

The **Overview** page says the same for platform admins: a red strip with one
line per component that needs attention ("The last media backup was 3 days
ago.", "The last database backup failed.", "No media backup has been
recorded."). Media that has never been backed up while the database has is the
red strip, not the neutral set-up notice, which shows only when neither
component has ever been backed up or tried.

**Where each answer comes from.** For each component:

- **Last good** is the newest `Succeeded` run that covered it and still has a
  verified file of that kind (not pruned), or the manifest when it is newer and
  was a successful backup with a verified file of that kind. A backup imported
  from cron counts only when the manifest it came with marks its files
  verified.
- **Last attempt** is the newest `Succeeded` or `Failed` run that covered it,
  or the manifest, whichever is newer. `Skipped` and `Canceled` runs don't
  count.
- **Failing closed.** A failed run that doesn't say what it covered counts
  against every component: a failed imported (cron) run, whose components are
  only the kinds of the files it left, and a failed run that names none. So
  does a failed manifest without a `"components"` key.

**When History can't be read** (a database error, a revoked grant), the status
comes from the manifest alone, as it did before #2219, rather than failing the
page or calling anything healthy. Each time, Kiln emits
`[:kiln_cms, :backups, :status, :history_unreadable]` (measurements
`%{count: 1}`, metadata `error`, the error's module); the warning "Backup
status from the manifest alone: the run history could not be read" is logged
at most once every 15 minutes, since the page asks every few seconds while a
backup runs.

**The manifest's `"components"`.** An in-app backup writes what it covered as
an additive `"components"` key in `manifest.json` (`["db"]`, `["media"]` or
`["db", "media"]`), on success and on failure; the manifest `version` stays 1.
`scripts/backup.sh` does not write it, and a manifest without it (cron's, or
one from an earlier release) covers the kinds of the files it lists.

**The manifest's `"stamp"`.** Both backup paths write the run's stamp
(`"20260805-031700"`, the one its file names and its History row carry) as an
additive `"stamp"` key; the `version` stays 1. The importer keys a failed
manifest that names no files by it. The stamp can't be recomputed from
`"started_at"`: the app takes the stamp when the backup is queued and records
the start a moment later, so the two can name different seconds. A manifest
without the key (one from an earlier release) is keyed by its `"started_at"`,
as before.

### Check that each destination is still reached

A fresh last backup can hide a destination that stopped receiving them: a
schedule that no longer covers it, a remote that fails every night while
another succeeds, a stored destination that was added and never sent to.
The off-site line above speaks only of the newest in-app backup, so the
status also asks, of every destination configured now, when a backup last
reached it (#2229). Platform admins only, like the rest of the page.

1. Open **Backups** (`/editor/backups`). When some destination hasn't been
   reached in time, the status panel adds one line per destination, in the
   alarm's red, and its border and icon turn to the alarm:
   - "No backup has reached NAS in 26 hours.": no backup has reached it
     within its threshold. The number is the threshold, not the time since
     the last one: the lowest `stale_after_hours` among the components that
     are late there, the one the **Alarm thresholds** section shows
     ([How a schedule sets the alarm threshold](#how-a-schedule-sets-the-alarm-threshold)).
   - "No backup has reached NAS in the last 8 days.": nothing reached it as
     far back as the status looked (the lookback, below).
   - "No media backup has reached NAS in 26 hours." (or "… in the last 8
     days."): this deployment backs up both the database and the media, and
     only the named one is late there.

   The line sits beside the last backup's off-site line, not in place of
   it: that one is about the newest backup, this one about the destination.
2. Open the **Overview** page (`/editor/overview`). Its backup strip turns
   red with the same lines, after the components' lines and the off-site
   line. Admins who are not platform admins see no strip.
3. Open the **Schedule** tab (`/editor/backups/schedules`). The same lines
   are in the warning box above the schedules, where a schedule that
   doesn't cover a component explains one.

The line names the destination by its redacted label: a stored
destination's **Name**, or `BACKUP_RCLONE_REMOTE` redacted. Never the key,
which for the env destination can carry the remote's text.

**What counts as reaching a destination.** For each component this
deployment backs up (**Database**, and **Media** with a `MEDIA_DIR`), the
destination is fresh when a backup of that component reached it within that
component's own threshold. A fresh database does not cover late media.

- Only `Succeeded` runs count. A partly off-site success counts for the
  destinations it reached. `Failed`, `Canceled` and `Skipped` runs never do,
  so the check errs toward the alarm.
- The run has a verified file of that component.
- An in-app run reached the destination when its entry for it is `ok`; a
  `failed` or `pending` entry doesn't count.
- An imported (cron) run reached it when one of its files records the
  destination as `ok`. The importer records this only for a successful
  manifest that names `BACKUP_RCLONE_REMOTE`, so cron counts for the env
  destination and never for a stored one.
- The time is the run's start, not when its file arrived there. A
  [re-send](#re-send-a-partly-off-site-backup) therefore counts as data of
  the time it was backed up.

**What is never listed.**

- Anything while backups are not available on the node serving the page,
  or while the destinations can't be read (counted as
  `destinations_unreadable`, [below](#how-an-in-app-backup-runs-2218)).
- A disabled destination.
- A stored destination, for a component, while it was created less than
  that component's threshold ago: it has had no chance to get one yet. The
  grace runs from when it was first created. A destination disabled and
  enabled again keeps that time, so it alarms at once if nothing reached it
  meanwhile.
- `BACKUP_RCLONE_REMOTE`, until some run of any age, the app's or cron's,
  has tried it. Until then host cron owns it and its own ping
  (`BACKUP_PING_URL`) is the alarm. While nothing in the lookback has
  tried it, each status read also looks through the whole run history for
  an attempt (one `EXISTS` query, `LIMIT 1`, which no index serves).
  Once anything has, it is judged like every other destination, so a
  remote the app fails on every night, or a `BACKUP_RCLONE_REMOTE` changed
  to one nothing has reached, is listed.

**How far back it looks.** One read of the run history through the
`started_at` index: the last eight days, or the longest component threshold
when that is longer, but never more than 31 days, and never more than the
newest 2000 runs. "In the last N days" is that lookback. A threshold longer
than 31 days alarms on "in the last 31 days".

When the 2000-run cap cuts the read short of a component's threshold (more
than 2000 runs within it), the read can't tell what happened before its
oldest run, so it fails open: a component that the read shows no backup of
on a destination is not listed for it, and "in the last N days" counts only
the days the read covered. A component it saw reach the destination too
long ago is still listed.

**On several nodes.** Which `BACKUP_RCLONE_REMOTE` there is follows the
environment of the node serving the page. In a cluster whose nodes set
different remotes, each node's panels speak of its own.

**When the read fails.** Each failure emits
`[:kiln_cms, :backups, :status, :destination_freshness_unreadable]`
(measurements `%{count: 1}`, metadata `error`, the error's module, and
`read`), and logs a warning at most once every 15 minutes for each `read`:

| `read` | What failed | What the status does |
|---|---|---|
| `:runs` | The run history read | Lists no destination: "Backup status can't tell when each off-site destination was last reached: the run history could not be read, so none is listed". |
| `:env_probe` | The probe for any attempt at `BACKUP_RCLONE_REMOTE` | Judges the env destination as tried, so it can be listed. |
| `:grace` | Reading when the stored destinations were created | Lists them without their grace period, so a new one can alarm early. |

**What can go wrong.**

- **The stored destination's media alarms and never clears, on a
  deployment whose media goes only through cron.** Cron
  (`scripts/backup.sh`) sends only to `BACKUP_RCLONE_REMOTE`, so a stored
  destination gets media only from an in-app backup that covers it. If the
  in-app schedules are database-only and cron takes the media, nothing ever
  sends media there, and "No media backup has reached NAS in …" stays once
  its grace period is over. That is true, not a false alarm: the
  destination holds no media. Have an in-app schedule cover the media
  ([Schedule backups in the app](#schedule-backups-in-the-app)), or, if
  the destination is meant for the database alone, accept the line or
  disable the destination.
- **A destination is listed although a backup reached it today.** That
  backup isn't counted: it failed or was canceled, its entry for the
  destination was `failed`, or it has no verified file of the late
  component. Check its History row.
- **Nothing is listed while a destination is clearly behind.** Backups are
  not available on the node serving the page, the destinations or the run
  history can't be read (the events above), or the 2000-run cap applies.

**Upgrade.** No migration and no setting; rolling the pin back is safe.
`status/0`'s map gains the additive `destinations_stale` key
(*Read it from code*, below).

#### Read it from code

`KilnCMS.Backups.status/0` lists each destination with a late component as
an entry of `destinations_stale`, in `KilnCMS.Backups.Destination.configured/0`
order (the env destination first, then the enabled stored ones), and `[]`
when none is:

```elixir
%{
  key: "dest:5f0c7c1e-…",     # the destination's key; never show it
  label: "NAS",               # its redacted name, what the panels show
  components: [:media],       # the late components, :db first
  last_at: ~U[2026-11-26 03:17:00Z], # newest time any of them reached it; nil when none did in the read
  hours: 26,                  # the lowest threshold among them
  lookback_days: 8            # how far back the read covered
}
```

`KilnCMSWeb.BackupComponents.freshness_lines/1` turns a status into the
lines the three pages show, each `%{id: id, text: text}`; `id` is
`"dest-<id>"` for a stored destination and `"env"` for the env one. The
elements are `#backup-headline-freshness-<id>` on the Backups page and
`#schedule-freshness-<id>` on the Schedule tab, both with
`data-role="freshness-notice"`.

### The app path and the shell path share one format

The in-app backup (`KilnCMS.Backups.Steps`) runs the same `pg_dump --format=custom --no-owner
--no-privileges`, writes to the same `db/kiln-db-<stamp>.dump` (`.dump.age` when
[backups are encrypted](#encrypting-backups)) under the same `$BACKUP_DIR`, uses the same `.partial`-then-rename discipline (the app's
temporary names also carry its step's job and attempt,
[below](#temporary-files-and-the-trash-directories)), and verifies with
the same `pg_restore --list` / `tar -tzf`. `backup.sh verify` and `restore.sh`
work on an app-made backup, and this page reports on a cron-made one, because
the formats are the same family, not two.

**Media is split the same way by both.** `backup.sh media` (and `all`) and the
app write a set of independent `tar.gz` parts,
`kiln-media-<stamp>.partNN.tar.gz`, when the media is bigger than one part
([below](#media-backups-in-parts-2218)); a library that fits in one part keeps
the single `kiln-media-<stamp>.tar.gz` name. Given the same media directory and
settings, both put the same files in the same parts under the same names. Every
part is a complete archive, so `tar -tzf` works on each and `restore.sh media`
accepts either shape. A glob such as `kiln-media-*.tar.gz` already matches the
`.partNN.tar.gz` names. What it leaves out is the checksum sidecar,
`kiln-media-<stamp>.sha256` (and `kiln-db-*.dump` leaves out
`kiln-db-<stamp>.sha256`). Without its sidecar a part set does not restore by
default ([below](#restore-a-media-set-that-has-several-parts)), and a dump
cannot be checked. So an rclone filter, a monitoring script or a retention job
of yours must take the sidecars too:

```bash
rclone copy /var/backups/kiln/media r2:kiln-backups/media \
  --include "kiln-media-*.tar.gz" --include "kiln-media-*.tar.gz.age" \
  --include "kiln-media-*.sha256"
rclone copy /var/backups/kiln/db r2:kiln-backups/db \
  --include "kiln-db-*.dump" --include "kiln-db-*.dump.age" \
  --include "kiln-db-*.sha256"
```

The `.age` patterns take [encrypted backups](#encrypting-backups):
`kiln-db-*.dump` doesn't match `kiln-db-<stamp>.dump.age`, so a filter
without them copies none of an encrypted backup's data, only its
sidecars. Neither matches a `.partial` file.

Don't widen it to `kiln-media-*`: that also copies a running backup's
`.partial` files (and a killed one's), and `restore.sh` refuses a set with one
beside it. The Backups page says the same in the `?` beside **Where backups
go** (**About copying backups**): "If you copy backups off this host yourself,
copy each backup's .sha256 files with it: without them a media backup in parts
won't restore, and nothing can check the others. The built-in off-site copy
already includes them." `BACKUP_RCLONE_REMOTE` copies every sidecar, so the
hint is for copies you make yourself. Why the two writers split media the same way is in [ADR 0042](decisions/0042-backup-sh-re-implements-the-media-planner-in-bash-and-both-change-in-the-same-pull-request.md).

The one difference is recovery. A failed in-app backup keeps its finished parts
so it can be [resumed](#media-backups-in-parts-2218); a failed cron run removes
the parts it wrote and keeps nothing to resume ([below](#cron-backups-in-parts)).

That constraint is why the app shells out to `pg_dump` and `tar` rather than
implementing them in Elixir: a hand-rolled export would be a second format
with a second restore procedure, and the restore path is where a backup system
earns its keep.

### Temporary files and the trash directories

Every file a backup writes goes to a temporary name first and is renamed into
place once it is complete, so nothing half-written ever carries a real
backup's name. The two writers name their temporary files differently:

- **`backup.sh`** writes `<name>.partial`, as it always has:
  `db/kiln-db-20261117-031700.dump.partial`. Its manifest is the exception:
  it goes to `manifest.json.<pid>-<random>.partial`
  (`manifest.json.48211-117342.partial`), where `<random>` is between 100000
  and 132767 (#2832). The script creates that file only if the name is
  free, and picks another number if it is taken.
- **An in-app backup step** writes `<name>.<job>-<attempt>.partial`, where
  `<job>` is the step's Oban job id and `<attempt>` its attempt (#2819):
  `db/kiln-db-20261117-031700.dump.48211-2.partial`,
  `media/kiln-media-20261117-031700.part02.tar.gz.48211-2.partial`,
  `media/kiln-media-20261117-031700.sha256.48211-2.partial`. The same tag is on
  the files in `.work/<stamp>/` (`state.json.48211-2.partial`,
  `plan.json.48211-2.partial`, the media file lists `part01.48211-2.list` and
  `part01.48211-2.run.list`) and on `manifest.json.48211-2.partial` at the top
  of `BACKUP_DIR`.
- **A manifest the app writes without a step**, the failure manifest of an
  interrupted backup recorded from outside its step, goes to
  `manifest.json.<random digits>.partial` (#2832).

**No two writers share a manifest temporary name.** A cron run and an
in-app backup that finish at the same moment each write their own file and
rename it over `manifest.json`, so `manifest.json` is always one writer's
complete file, the one that renamed last. Before #2832 both wrote
`manifest.json.partial`, and could publish a mix of the two. The random and
`<pid>-<random>` names keep writers apart; they fence nothing, since cron
takes no lock.

A manifest temporary file is renamed a moment after it is written, so one
left at the top of `BACKUP_DIR` belongs to a writer stopped in between. Once
it is more than 60 minutes old, the start of the next in-app backup and
`backup.sh prune` (which also runs at the end of every `backup.sh all` that
succeeds) both remove it. They remove only `manifest.json.<digits>.partial`
and `manifest.json.<digits>-<digits>.partial`. The plain
`manifest.json.partial` that an older `backup.sh` writes is never removed by
either; delete one by hand once no older script is running.

The same two remove a `.kiln-dir-id.<uuid>.tmp` at the top of `BACKUP_DIR`
once it is more than 60 minutes old (#2849). The app writes the
[backup-directory id](#several-nodes-and-the-backup-lock) to that name and
links it to `.kiln-dir-id` a moment later, so one that old was left by a node
stopped in between. Nothing reads it. `backup.sh` never writes one, but a
host that backs up only with cron gets them from each node's heartbeat, which
is why `backup.sh prune` removes them too and prints each one it removes.
Both remove only regular files with exactly that name (a lowercase UUID);
`prune` keeps a file whose age it can't read, with a warning.

A step writes, checks (`pg_restore --list`, `tar -tzf`) and hashes its file
under that name, outside the backup lock. Only the rename into place runs
under the lock, and only while the step still holds the backup
([Several nodes and the backup lock](#several-nodes-and-the-backup-lock)). So
two steps of the same backup, a resume and a step that outlived its Cancel,
never write the same file, and the one that lost the lock can't rename its
file over the resume's. Why is in
[ADR 0067](decisions/0067-a-backup-steps-temporary-files-are-its-own-and-only-their-rename-is-fenced.md).

Every reader takes both shapes as the same thing, a file still being written:
retention's "in flight" rule, the importer, History, the start step's sweep,
`backup.sh prune` and `verify`, and `restore.sh`. A media part or dump that
fails on every attempt leaves a file already under its final name (from an
earlier attempt) as it was, which can leave it without a matching sidecar.
Nothing trusts such a file: a resume reuses a file only when its hash matches
the one recorded in `state.json`, and retention deletes the incomplete unit
once it ages out.

**Deleting goes through a trash directory.** When a step has to delete
something of the backup's (a leftover `.work/<stamp>/` at a fresh start, an
earlier plan's media files under the same stamp, the work directory at the
end, a dump whose sidecar couldn't be written), it moves it aside into a trash
directory with one rename under the lock, and deletes it after the lock is
released. The trash is on the same file system as what it holds, because a
rename can't cross one:

| Moved from | Into |
|---|---|
| `.work/<stamp>/` | `.work/.trash/<stamp>.<job>-<attempt>.work/` |
| a file in `db/` | `db/.kiln-trash/<stamp>.<job>-<attempt>.db/` |
| a file in `media/` | `media/.kiln-trash/<stamp>.<job>-<attempt>.media/` |

These directories are normally empty. An entry stays only when a node stopped
between moving something aside and deleting it, and the start of the next
in-app backup removes it, whatever its age. The `.kiln-trash` directories
themselves stay once created. Retention, the importer, History, `backup.sh`
and `restore.sh` never look inside them. If a rename fails because the file
is on another file system after all (a single file bind-mounted on its own),
the step deletes that file in place, under the lock.

**During a rolling upgrade**, update `scripts/backup.sh` on the host in the
same rollout. A node still on an older release, or an older `backup.sh`, does
not recognize a tagged name:

- its retention and importer don't count it as in flight, and its start-step
  sweep removes it as an unrecognized `.partial` once it is an hour old. The
  backup it belongs to is still protected by its `.work/<stamp>/` directory;
- an older `backup.sh prune` neither counts nor removes it;
- History on an older node can show a media set as complete while one of its
  parts is being rebuilt under a tagged name (display only);
- an older node that plans the media removes the tagged file lists of an
  earlier plan, which nothing needs once its own `plan.json` replaces them;
- after a rollback, an older node reads a `plan.json` that names tagged lists,
  and uses them as it would any list.

### Which database URL the backup tools accept (#2719)

`pg_dump`, `pg_restore` and `psql` read a connection string as a URL only
when it starts with `postgres://` or `postgresql://`, in lower case. Kiln
documents `DATABASE_URL` as `ecto://…`, so every Kiln path that hands a URL to
them rewrites a leading `ecto://` (in any case) to `postgres://` first, and
lower-cases a `POSTGRES://` or `PostgreSQL://` scheme:

| Path | Reads |
|---|---|
| In-app backup | `BACKUP_DATABASE_URL`, else `DATABASE_URL` when it names the database the app is connected to, else a URL rebuilt from the Repo |
| [Demo reset](demo-mode.md) | the same URL as the in-app backup |
| `scripts/backup.sh` | `DATABASE_URL` |
| `scripts/restore.sh` | `RESTORE_DATABASE_URL` |
| `scripts/staging.sh` | `PROD_DATABASE_URL`, `STAGING_DATABASE_URL` |

So `ecto://`, `postgres://` and `postgresql://` all work, and the host part
(several hosts, an IPv6 `[::1]`) reaches libpq as you wrote it.

**The query parameters only Ecto reads are translated (#2833).** libpq
refuses any parameter it doesn't know, by name
(`pg_dump: error: invalid URI query parameter: "pool_size"`), so before a URL
reaches the tools, every path above changes the ones Ecto itself defines.
Keys and values are compared after percent-decoding, as both Ecto and libpq
decode them (`%73sl=%66alse` is `ssl=false`):

| In the URL | What the tools get | Why |
|---|---|---|
| `ssl=false` | `sslmode=disable`, in the same place | Ecto reads it as "no TLS" for the app's own connection, whatever `DATABASE_SSL` says, so the tools connect the same way |
| `pool_size`, `timeout`, `idle_interval` | dropped (and a `?` left with nothing after it) | Ecto's pool settings; none changes which server is reached or how securely |
| `ssl=true` | kept: libpq reads it as `sslmode=require` | but see [How the backup tools choose TLS](#how-the-backup-tools-choose-tls-2830): when the app verifies the server, it is replaced by the stronger mode |
| anything else | kept as written | |

```text
ecto://kiln:…@db/kiln_prod?ssl=false&pool_size=10   →   postgres://kiln@db/kiln_prod?sslmode=disable
```

Anything else libpq doesn't know still fails by name. That includes
`ssl=1` and `ssl=FALSE` (Ecto reads neither as `false`) and Ecto's
`socket_dir`, which is kept on purpose: it decides which server the app
reaches, and dropping it would point the dump at another one. For a socket,
write libpq's form, `postgres:///kiln_prod?host=/run/postgresql`, in
`BACKUP_DATABASE_URL` (in-app) or in `DATABASE_URL` on the cron line.

Only the URL given to the tools is translated. `restore.sh drill` and
`staging.sh up` still print the URL as you wrote it (password removed), and
`staging.sh` hands `STAGING_DATABASE_URL` to the app's migrate and scrub
commands untranslated: Ecto reads `ssl=false` and `pool_size` itself there.

**`staging.sh up` and `down` take only a URL that names its database
(#2722).** Before they create, copy into or drop anything, both read the
database name from `STAGING_DATABASE_URL`'s path and refuse a name that does
not look like a throwaway clone (see
[what they check](staging-environments.md#what-up-and-down-check-before-they-create-or-drop)). So for them the URL must
be `postgres://`, `postgresql://` or `ecto://`, with the database in its path
and no `dbname` in its query. The passwordless `key=value` string and the bare
database name that the table below passes through are refused there, because
their database can't be checked. `createdb` and `dropdb` then connect to the
URL's own host, port and user, not libpq's default server. `staging.sh scrub`
does no such check of its own: it hands the URL to the app, whose scrub
refuses a name that doesn't look throwaway.

**A `key=value` connection string is accepted only without a password
(#2831).** A string that is not a `postgres://` or `postgresql://` URL after
the scheme rewrite is passed through unchanged when it carries no secret, and
refused before any tool runs when it does:

| String | Result |
|---|---|
| `host=/run/postgresql dbname=kiln_prod` | passed through as written |
| `kiln_prod` (a bare database name) | passed through as written |
| `host=db password=hunter2 dbname=kiln` | refused |
| `host=db sslpassword=… dbname=kiln` | refused |
| `host=db PASSWORD=hunter2 dbname=kiln` (any case) | refused |
| `dbname='postgres://kiln:hunter2@db/kiln'` | refused (libpq would expand it into that URL) |
| `mysql://u:pw@h/db`, or a URL with a leading space | refused (contains `://` but is not a URL libpq reads) |

The reason: libpq's `key=value` syntax (quoting, backslash escapes, a
`dbname` that is itself a URL) can't be rewritten safely, so a password in
it would sit in the tool's command line for the whole dump, and libpq
echoes an unreadable string back in its errors. `password` and `sslpassword`
are refused in any case (`PASSWORD=`, `Password=`). libpq reads only the
lower-case keywords and would refuse another case itself, but only after the
tool had started with the value in its command line, where execve auditing,
process accounting and EDR agents record it. A refused string fails with:

```text
BACKUP_DATABASE_URL (or DATABASE_URL) is not a postgres:// URL and holds a password or another URL, which would sit in the command line of pg_dump, pg_restore and psql for every process on the host to read. Write it as a postgres:// URL, password included (postgres:///database?host=/socket/dir for a Unix socket), or put the password in PGPASSWORD or ~/.pgpass.
```

The scripts print the same sentence after `error: DATABASE_URL`,
`RESTORE_DATABASE_URL`, `PROD_DATABASE_URL` or `STAGING_DATABASE_URL`, and
`backup.sh all` records it in the failure manifest. In the app, the backup
fails at once (no retry), and a demo reset or golden capture fails with it.
Rewrite the string as a URL, password included:

```bash
# was: host=/run/postgresql user=kiln password=hunter2 dbname=kiln_prod
BACKUP_DATABASE_URL=postgres://kiln:hunter2@/kiln_prod?host=/run/postgresql
```

**A URL with `sslpassword` is refused (#3049).** `sslpassword` is the
passphrase of an encrypted client key (`sslkey`). Unlike the password, libpq
has no environment variable for it, so the only way to hand it to `pg_dump`,
`pg_restore` or `psql` is the command line, where every process on the host
can read it. A `postgres://`, `postgresql://` or `ecto://` URL whose query
carries `sslpassword=` (also when the name is escaped, `sslpass%77ord=`, and
also when it is empty) is refused before any tool runs, on every path above,
with:

```text
BACKUP_DATABASE_URL (or DATABASE_URL) carries sslpassword, the passphrase of an encrypted client key, which would sit in the command line of pg_dump, pg_restore and psql for every process on the host to read (libpq has no environment variable for it). Use a client key file that is not encrypted, readable only by its owner (chmod 0600), or decrypt the one you have (openssl pkey -in client.key -out client.key.plain), and drop sslpassword from the URL.
```

The scripts print it after their own variable's name, as above. To fix it,
point `sslkey` at a key that is not encrypted and readable only by the user
the tools run as:

```bash
openssl pkey -in client.key -out client.key.plain   # asks for the passphrase once
chmod 0600 client.key.plain
# was: postgres://kiln@db/kiln_prod?sslmode=verify-full&sslkey=/etc/kiln/client.key&sslpassword=…
BACKUP_DATABASE_URL=postgres://kiln@db/kiln_prod?sslmode=verify-full&sslkey=/etc/kiln/client.key.plain
```

Every spelling is refused: `SSLPASSWORD=`, `SslPassword=` and an escaped
`%53slPassword=` as well. libpq reads only `sslpassword` and would refuse the
others by name, but only after the tool had started with the value in its
command line, where execve auditing, process accounting and EDR agents
record it. No URL that works is refused.

### The database password stays out of the pg_dump command line (#2726)

A process's arguments are readable by every user on the host, through
`/proc/<pid>/cmdline` and `ps`, for as long as it runs. So neither the app nor
the scripts put the database password there. Each takes it out of the URL and
gives it to the one `pg_dump`, `pg_restore` or `psql` that needs it as
`PGPASSWORD` (the scripts set it in a subshell around that command, so
`rclone`, `tar` and `curl` never see it):

| URL | the command's argument | its `PGPASSWORD` |
|---|---|---|
| `ecto://kiln:hunter2@postgres/kiln_prod` | `postgres://kiln@postgres/kiln_prod` | `hunter2` |
| `postgres://kiln:p%40ss@db/kiln?sslmode=require` | `postgres://kiln@db/kiln?sslmode=require` | `p@ss` |
| `postgres://kiln@db/kiln?sslmode=require&password=hunter2` | `postgres://kiln@db/kiln?sslmode=require` | `hunter2` |
| `postgres://kiln:a@db/kiln?password=b` | `postgres://kiln@db/kiln` | `b` |
| `postgres://kiln@db/kiln` | `postgres://kiln@db/kiln` | not set: yours, or `~/.pgpass`, applies |
| `host=db password=hunter2 dbname=kiln` | refused, nothing runs ([above](#which-database-url-the-backup-tools-accept-2719)) | |
| `postgres://kiln@db/kiln?sslkey=/k.key&sslpassword=…` | refused, nothing runs ([above](#which-database-url-the-backup-tools-accept-2719)) | |
| `postgres://kiln@db/kiln?PASSWORD=hunter2` (any spelling but `password`) | refused, nothing runs: libpq doesn't read it, so it can't be moved; write `password` | |

The URL is split where libpq splits it:

- **The user and password end at the first `@` before the first `/`.** Write an
  `@` in the password as `%40`: `postgres://u:p@ss@h/db` gives the password
  `p`. A `?` or `#` before that `@` is part of the password.
- **Percent-escapes in the password are decoded** (`%40` is `@`, `%25` is `%`);
  `+` stays a `+`, and a malformed escape such as `%zz` stays as written.
- **A `password=` query parameter is moved too**, also when its name is
  escaped (`pass%77ord=`). With a password in both places, the query one
  wins, as in libpq. Only the lower-case name is: libpq reads no other, so
  `PASSWORD=` or `Password=` is refused (#3049).
- **A URL without a password** (or with an empty one, `kiln:@db`) keeps its
  user part as written (only the scheme and Ecto's query parameters change),
  so your own `PGPASSWORD` or `~/.pgpass` decides.
- **A `key=value` string with a password is refused** (#2831), and one
  without is passed as it is. Use a URL.
- **A URL with `sslpassword` is refused** (#3049): libpq can't read a client
  key's passphrase from the environment. Use a key that is not encrypted.

The scripts don't print it either. `restore.sh drill` suggests a
`STAGING_DATABASE_URL=… ./scripts/staging.sh scrub` line with the password
removed, and `staging.sh up` prints the staging `DATABASE_URL=` the same way;
both say "password not shown". Put the password back in the URL, or export
`PGPASSWORD`, before using them.

### How the backup tools choose TLS (#2830)

The app's own database connection is encrypted unless `DATABASE_SSL` is off,
and verifies the server when `DATABASE_SSL_CACERTFILE` is set
([database TLS](environment-variables.md#database-tls)). libpq's default is
weaker: `sslmode=prefer` falls back to cleartext without a word when TLS
fails, and never checks the certificate. So the in-app backup and the demo
reset and golden capture give `pg_dump` and `psql` a `PGSSLMODE` (and
sometimes `PGSSLROOTCERT`) that matches the app's connection, in their own
environment only:

| The app connects with | The tools get |
|---|---|
| `DATABASE_SSL` off (or `ssl=false` in the URL the app reads) | nothing: libpq's default (`prefer`) |
| `DATABASE_SSL` on (the default), no `DATABASE_SSL_CACERTFILE` | `PGSSLMODE=require`: encrypted, certificate not checked, as the app does |
| `DATABASE_SSL` on with `DATABASE_SSL_CACERTFILE=/path/ca.pem` | `PGSSLMODE=verify-full`, `PGSSLROOTCERT=/path/ca.pem` |
| any other configuration that verifies the server (`ssl: true`, `cacerts`, set in code) | `PGSSLMODE=verify-full`, `PGSSLROOTCERT=system` (the system trust store; libpq 16 or later) |

The rule follows the Repo's effective `:ssl` option, after Ecto has merged
the URL's own `ssl=` into it, so it cannot disagree with the connection the
app is actually using.

**Your explicit choice wins, even a weaker one.** Nothing is added when:

- the URL has `sslmode=` or `requiressl=` in its query
  (`?sslmode=verify-full&sslrootcert=/etc/kiln/ca.pem`), or
- `PGSSLMODE` is set, and not blank, in the app's environment (the tools
  inherit it).

That is by design: it lets you reach a backup host the app's settings don't
fit (a replica over a private network, a cert issued to a different name).
It also means `?sslmode=disable`, or `PGSSLMODE=prefer`, makes the backup
weaker than the app, and Kiln does not warn about it.

Two settings are **not** treated as that choice, because neither alone makes
libpq require TLS:

- **A root certificate alone** (`sslrootcert=` in the URL, or a non-blank
  `PGSSLROOTCERT` in the environment). Your certificate is kept and no
  `PGSSLROOTCERT` is added; `PGSSLMODE` is still set to the mode in the
  table, except that `require` becomes `verify-full` when the certificate is
  `system` (libpq refuses `system` with a weaker mode).
- **Ecto's `ssl=true` in the URL.** libpq reads it as `sslmode=require`.
  When the app only requires TLS, it stays and nothing is added. When the
  app verifies the server, `ssl=true` is removed from the tools' URL and
  `PGSSLMODE=verify-full` applies, so the backup is never weaker than the
  app.

A Unix-socket connection is unaffected: libpq does not use TLS over a
socket, whatever `PGSSLMODE` says.

**What can now fail, and the fix.** With `DATABASE_SSL` on (the default),
an in-app backup now requires TLS where it used to fall back to cleartext:

- `BACKUP_DATABASE_URL` points at another server that offers no TLS: the
  run fails with `pg_dump exited 1: … server does not support SSL, but SSL
  was required`. Add `?sslmode=disable` (or `prefer`) to that URL if the
  link is private, or enable TLS on that server.
- With `DATABASE_SSL_CACERTFILE` set, `BACKUP_DATABASE_URL` names a host the
  certificate doesn't list (an IP address, an internal alias): libpq's
  `verify-full` checks the name in that URL. Use a name on the
  certificate, or set `?sslmode=verify-ca&sslrootcert=/path/ca.pem` to
  check the chain without the name.
- `DATABASE_SSL_CACERTFILE` holds only an intermediate CA. The app's
  connection accepts a chain that ends at it; libpq needs the root
  certificate too. Put the root (and the intermediate) in the file.

**Cron and the other scripts don't read `DATABASE_SSL`.** `backup.sh`,
`restore.sh` and `staging.sh` run outside the app, and a cron line can't see
the app's `DATABASE_SSL`, so they add no TLS settings of their own. Put the
mode in the URL itself:

```cron
17 3 * * * kiln  DATABASE_URL='postgres://kiln:…@db.example.com/kiln_prod?sslmode=verify-full&sslrootcert=/etc/kiln/ca.pem' \
  BACKUP_DIR=/var/backups/kiln \
  /opt/kiln_cms/scripts/backup.sh all >> /var/log/kiln-backup.log 2>&1
```

(`?sslmode=require` to encrypt without checking the certificate, as the app
does without a CA file.) An exported `PGSSLMODE`/`PGSSLROOTCERT` works too.

### When pg_dump waits for a table lock (#2844)

`pg_dump` takes a shared lock on every table it dumps. A migration,
`VACUUM FULL` or another long transaction holding a conflicting lock used to
make it wait for as long as that lock was held: forever in cron, and up to
the step's 2-hour job timeout in the app. Every `pg_dump` Kiln runs (the
in-app backup, `backup.sh db`/`all`, and the demo golden capture) is now
given `--lock-wait-timeout`, set by `BACKUP_LOCK_WAIT_SECONDS`:

- **Default 600** (10 minutes). Any whole number of seconds from 1 to 3600.
  Anything else (`0`, `10m`, `5000`) keeps 600 and warns: at boot in the
  app, on stderr from `backup.sh`. There is no "wait forever": pg_dump reads
  `0` that way, so it is refused.
- **It applies to each `LOCK TABLE`** separately. A dump blocked on several
  tables in turn can wait several times the value.
- **Set it for both paths**, in the app's environment and on the cron line;
  each reads its own copy.
- `pg_restore`, `psql` and `staging.sh` don't take it.

To change it, set the variable and restart the app (or edit the cron line):

```bash
BACKUP_LOCK_WAIT_SECONDS=120
```

**What a lock timeout looks like.** pg_dump implements the option as a
statement timeout around each `LOCK TABLE`, so its own words don't mention a
lock. Kiln recognizes that pair and records:

```text
pg_dump waited longer than BACKUP_LOCK_WAIT_SECONDS (600 s) for a table lock and gave up: another session held a conflicting lock (a migration, VACUUM FULL, a long transaction). pg_dump said: pg_dump: error: query failed: ERROR:  canceling statement due to statement timeout / pg_dump: detail: Query was: LOCK TABLE public.pages IN ACCESS SHARE MODE
```

(That is the cron manifest's form, one line. The app keeps pg_dump's line
break where the ` / ` is.)

In the app, this is the dump step's error in the run's log, and the step is
retried like any failed dump (after 1, 5 and 15 minutes); the run's error
when it fails for good. From cron, `backup.sh all` writes it to the failure
manifest, which the Backups page shows under **Last run failed**: the last
five lines of pg_dump's stderr, newlines joined with ` / `, a URL password of
6 or more characters replaced with `***`, cut to 500 characters. Any other
`pg_dump` failure is recorded the same way, as `pg_dump exited <status>:
<its last lines>`, where the manifest used to say only `backup.sh exited
<status> - see the backup log`. pg_dump's full stderr is still in the log.

Find what holds the lock with `pg_locks` joined to `pg_stat_activity`, and
schedule backups away from migrations and maintenance windows.

### How an in-app backup runs (#2218)

An in-app backup is a chain of Oban jobs, one per step, on the `backup_steps`
queue, or, for the steps that must run where the backup's files are, on the
queue of its backup directory, `backup_dir_<id>`
([Several nodes and the backup lock](#several-nodes-and-the-backup-lock)):

**start** → **dump** → **plan** → **archive** (one job per media part) →
**checksum** → **prune** → **offsite** (one job per off-site destination) →
**finish**

`dump` runs only when the backup covers the database, and `plan`, `archive` and
`checksum` only when it covers the media and there is a media directory; a step
with nothing to do hands straight over to the next one that has
([Back up only the database or only the media](#back-up-only-the-database-or-only-the-media)).
Each step reads what the previous ones did from `.work/<stamp>/state.json`, does its
own work and hands over to the next. A failure therefore costs one step, not the
whole backup: a database dump that verified is not taken again because the
fourth media part failed.

**Off-site, one destination at a time (#2220).** The start step settles where
the backup is sent: `BACKUP_RCLONE_REMOTE` first, when it is set, then each
enabled destination on the **Destinations** tab, in that tab's order
([Send backups to several destinations](#send-backups-to-several-destinations)).
`offsite` then runs once per destination, each with its own attempts. A
destination that still fails on its last attempt is recorded failed and the
backup moves on to the next one; the backup fails only when it reached none
of them, and succeeds **partly off-site** when it reached some
([When a backup reaches only some destinations](#when-a-backup-reaches-only-some-destinations)).
With `BACKUP_RCLONE_REMOTE` as the only destination, nothing about this step
changed: the same `rclone copy` commands, log lines and errors as before.

**One at a time, cluster-wide.** A lock in the database (one row in
`backup_locks`) lets one chain run at a time across every node. A backup asked
for while one runs waits behind it ([below](#back-up-while-another-backup-runs)).

**Retries.** Each step has four attempts, 1, 5 and 15 minutes apart, and at
most 2 hours per attempt. Neither is configurable. The run's log in History
records each failed attempt. After the fourth, the backup fails.

**When a step is interrupted.** A step writes what it did to `state.json`
before it hands over to the next one, so a step that fails, times out or is
[taken back from a stopped node](#several-nodes-and-the-backup-lock) is run
again from what the earlier steps recorded, under the same stamp. A step run
again, whether its first attempt stopped halfway or stopped just after it
wrote `state.json`, reuses what is already done:

- a database dump that verified, once its sha256 and size are checked again
  ("Database dump reused from the original attempt … sha256 re-verified");
- each media part that verified, checked the same way ("Reused N of M media
  part(s) from the original attempt"). A part or a dump that no longer
  matches is rebuilt;
- the media plan, which is frozen when it is first made, so the parts keep
  the same files;
- at each destination, the files this backup already sent there with the same
  sha256.

A step run again after its `state.json` landed lists each file once, in the
manifest, the checksum sidecars and History. (Earlier releases listed that
step's files twice, and the off-site copy then refused the sidecar, "the
checksum file changed after it was written", and failed the backup.)

A finish interrupted after it had closed the run (the run reads `Succeeded`,
or the manifest is already written ok for this stamp) has finished the
backup: its retry, its take-back or the cleanup of its ended job only does
the bookkeeping that is left. It closes a run still `Running` as succeeded,
recording a destination it never got to as failed ("not attempted: its
off-site step never ran"), syncs the
[`.good`](#the-last-good-marker) and [`.hold`](#the-hold-markers) markers,
releases the lock and starts the queued backup. The server log says "Backup
complete … (finished after an interruption)". If the run can't be read, a
retry tries again; when no retry is left, the backup is recorded as
interrupted, as before.

The 2-hour limit is per attempt of one step, and every media part and every
destination is a step of its own. There is no limit on the whole backup: one
with many parts or destinations can run for longer than 2 hours, but a single
part, upload or database dump that needs more fails each attempt.

**Failures a retry cannot fix fail at once**, without spending the remaining
attempts:

| Failure | Error on the run | What to do |
|---|---|---|
| A media part changed on disk between being archived and being checksummed | "Media part(s) changed on disk between being archived and being checksummed: `<names>`. Something other than this backup wrote to the backup directory; Resume rebuilds the changed part(s)." | Find what writes to `BACKUP_DIR`, then **Resume**: it rebuilds only the parts whose hash no longer matches. |
| A file refused before its off-site copy, at any destination | "Off-site copy REFUSED for …" | [When an off-site copy is refused](#when-an-off-site-copy-is-refused). |
| Too little free space for the dump or the media (#2423) | "Not enough free space for the database dump in `<dir>`: 1.1 GB free, about 3.4 GB needed. Free up space there, or point BACKUP_DIR at a larger disk (BACKUP_FREE_SPACE_CHECK=false skips this check)" (or "the media archive", "the media file lists") | Free space on that disk, or move `BACKUP_DIR`, then take a new backup or **Resume**. If the media would fit after compression, set `BACKUP_FREE_SPACE_CHECK=false`. See **Disk space** in [Media backups in parts](#media-backups-in-parts-2218). |
| The work state is gone, or belongs to another backup (except at a finish that had already closed the run, [above](#how-an-in-app-backup-runs-2218)) | "The backup's work state (.work/`<stamp>`/state.json) is missing or belongs to another backup; nothing more can be done for this one" | Take a new backup. No failure manifest is written, so the panel keeps showing the previous backup. |

**When a backup fails**, it writes a failure manifest (when its `state.json`
is there to say what landed), marks the run `Failed`, releases the lock and
starts the queued backup, if there is one. A backup interrupted from outside
its step writes its failure manifest after the release, and only until the
queued backup's start step has run
([Several nodes and the backup lock](#several-nodes-and-the-backup-lock)). A backup the deployment cannot run
at all (`BACKUP_ENABLED=false`, no `pg_dump` in the image on the node that
picked up the start step) is a `Skipped` row and leaves `manifest.json` alone,
as before.

**Telemetry.** The chain, the heartbeat and the marker sync emit, each with measurements `%{count: 1}`:

| Event | Metadata | When |
|---|---|---|
| `[:kiln_cms, :backups, :chain, :settled]` | `chain`, `stamp`, `outcome` (`:ok` or `{:error, reason}`) | A chain ended: succeeded, failed, canceled or refused at its start. |
| `[:kiln_cms, :backups, :request, :folded]` | `trigger`, `resume`, `components` (the folding request's; `nil` for everything or a resume) | A request folded into the queued one. |
| `[:kiln_cms, :backups, :lock, :reclaimed]` | `chain`, `stamp`, `step`, `node`, `outcome` (`:requeued` or `:interrupted`) | A step was taken back from a node that stopped responding ([below](#several-nodes-and-the-backup-lock)). |
| `[:kiln_cms, :backups, :lock, :stranded]` | `chain`, `stamp`, `step`, `queue`, `outcome` (`:moved_back`, `:returned` or `:interrupted`) | The backup's step had waited in a backup directory's queue that no node runs: moved back to `backup_steps`, or the backup failed ([below](#jobs-left-in-a-directory-queue)). |
| `[:kiln_cms, :backups, :dir_queue, :started]` | `queue`, `node` | A backup directory's queue began running on this node ([below](#which-node-runs-a-step)). |
| `[:kiln_cms, :backups, :dir_queue, :paused]` | `queue`, `node`, `reason` (`:changed`: the directory now has another id; `:gone`: no id for 180 seconds) | This node paused a backup directory's queue. |
| `[:kiln_cms, :backups, :dir_queue, :resumed]` | `queue`, `node` | This node resumed a queue it had paused, because the directory's id came back. |
| `[:kiln_cms, :backups, :dir_queue, :start_failed]` | `queue`, `node` | A backup directory's queue hadn't started on this node three ticks after the first try. Once per queue until it starts. Check Oban's notifier. |
| `[:kiln_cms, :backups, :dir_queue, :routed]` | `queue` (where the job went), `from` (the queue it was in), `worker` | A node without the directory moved a job it fetched into the directory's queue. |
| `[:kiln_cms, :backups, :status, :history_unreadable]` | `error` (the error's module) | The status could not read History and fell back to the manifest ([above](#check-the-last-backup-of-each-component)). |
| `[:kiln_cms, :backups, :offsite, :partial]` | `stamp`, `chain`, `missed` (the keys of the destinations not reached); measurements also `reached` and `total` | A backup finished having reached some of its off-site destinations but not all ([below](#when-a-backup-reaches-only-some-destinations)). |
| `[:kiln_cms, :backups, :heartbeat, :dir_id_timeout]` | `node`; measurements also `waited_ms` | A heartbeat beat with no backup-directory id because reading `.kiln-dir-id` is held up, once per beat while it is ([below](#the-backup-directory-id-read-2848)). |
| `[:kiln_cms, :backups, :marker_sync, :timeout]` | `phase` (`:dir_id` or `:sync`); measurements also `waited_ms` | A last-good marker sync job stopped waiting on the backup directory's id read or sync and gave up for the slot ([below](#the-marker-sync-on-a-hung-backup-directory-3079)). |
| `[:kiln_cms, :backups, :offsite, :failed]` | `stamp`, `chain`, `reason` (`:destinations_unreadable`) | A backup finished without reaching any destination because the destinations table couldn't be read and `BACKUP_RCLONE_REMOTE` is not set: it stays Succeeded, marked not copied off-site (#2951). |
| `[:kiln_cms, :backups, :status, :destinations_unreadable]` | `error` (the error's module) | The status couldn't read which destinations are configured, on every status read while it can't: the partly off-site alarm was left as recorded, and no destination's freshness was checked (logged at most every 15 minutes) (#2951, #2229). |
| `[:kiln_cms, :backups, :status, :destination_freshness_unreadable]` | `error` (the error's module), `read` (`:runs`, `:env_probe` or `:grace`) | A read behind the destinations' freshness failed: nothing was listed, the env destination was judged as tried, or the stored ones were listed without their grace period ([above](#check-that-each-destination-is-still-reached)). Logged at most every 15 minutes for each `read`. |
| `[:kiln_cms, :backups, :resend, :requested]` | `stamp`, `chain`; measurements also `targets` and `skipped` (how many destinations) | A re-send of a partly off-site backup took the lock ([Re-send a partly off-site backup](#re-send-a-partly-off-site-backup)). |
| `[:kiln_cms, :backups, :resend, :destination]` | `stamp`, `chain`, `destination` (its key), `status` (`:ok`, `:failed`, `:skipped`, `:refused`, `:missing` or `:unreadable`); measurements also `files_ok` and `files_total` | One destination of a re-send settled. |
| `[:kiln_cms, :backups, :resend, :stop]` | `stamp`, `chain`, `outcome` (`:done`, `:refused`, `:local_files_missing`, `:unreadable_file`, `:stopped`, `:interrupted` or `:canceled`), `offsite_status` (what the run's destinations now add up to, nil when unknown); measurements also `reached` and `total` | A re-send ended. |
| `[:kiln_cms, :backups, :ping, :sent]` | `schedule_id`, `kind` (`"success"` or `"fail"`), `reason` (`nil`) | A schedule's ping URL answered `2xx` ([Ping an outside check after each scheduled backup](#ping-an-outside-check-after-each-scheduled-backup)). |
| `[:kiln_cms, :backups, :ping, :failed]` | `schedule_id`, `kind`, `reason` (`:http_4xx`, `:http_5xx`, `:redirect`, `:refused`, `:timeout`, `:dns` or `:transport`) | A ping didn't get a `2xx`, on each attempt. `:http_5xx`, `:timeout`, `:dns` and `:transport` are retried. Neither event carries the URL. |

The in-app schedules emit their own events,
`[:kiln_cms, :backups, :schedule, …]` and
`[:kiln_cms, :backups, :status, :schedules_unreadable]`
([The scheduler job](#the-scheduler-job)).

### Follow a running backup

The **Backups** page and the **Log** tab follow a running backup without a
reload. Each re-reads the database every 3 seconds while a backup runs, and,
on a node clustered with the one running the step, also about half a second
after the backup records something (#3489, part of #2230). Platform admins
only, like the rest of the page.

1. Open **Backups** (`/editor/backups`) while a backup runs. The strip below
   **Back up now** names the step and the stamp
   ([Back up while another backup runs](#back-up-while-another-backup-runs)),
   with a thin bar under them that screen readers announce as "Backup
   progress", "About 28% done".
2. Leave the page open. The strip changes as each step starts, and when the
   backup ends it goes and the backup's row in **History** shows how it
   ended. A page opened before the backup started picks it up too, on a
   clustered node: a backup started by a schedule or another admin appears
   on the strip without a reload.
3. Click **View log** on the backup's `Running` row (or open the **Log** tab).
   New lines appear as each step finishes
   ([Read and download the log of a backup](#read-and-download-the-log-of-a-backup)).

**What the bar measures.** Steps, not bytes or time. Each step of a fresh
backup after **start** is an equal seventh of the bar, so it reads 0 while
the database is dumped, 14 while the media archive is planned, from 28 toward 42
across the media parts, 42 while they are checked, 57 for retention, 71
while copying off-site and 85 while finishing. A backup of the database
only goes from 0 straight to 57, since it has no media steps. The media parts split their seventh only on a node that knows how
many parts there are (the one that has the backup's directory, as with
"part 2 of 5"); elsewhere the bar stays at 28 through the parts. A re-send
goes by destinations: the first of two reads 0, the second 50. The bar
never reads 100, since a backup still holding the lock hasn't finished,
and there is none while a resume waits to start. One slow step (a large
dump, a long upload) holds the bar where it is for as long as it takes.

**The database is what the page shows.** The half-second re-read is
prompted by a `Phoenix.PubSub` message, and a message only reaches the nodes
clustered with the one that sent it ([Optional infrastructure](deploy.md#optional-infrastructure)).
The page never shows what a message says; it re-reads what it shows, as its
3-second read does, so a lost message costs at most those 3 seconds.
Several messages close together make one re-read. Some changes are not
announced and reach the page only at its 3-second read:

- the lock changes a **Cancel** makes. The end of the canceled backup is
  announced instead, once the cancel has committed;
- run changes made outside a running step: an import of cron's backups,
  the canceled run's own status, and retention marking older runs pruned;
- anything at all, on a node not clustered with the one that made the
  change.

A message names only the backup (its chain, stamp and run id) and where it
is (its step, part and phase, and the percent). It never carries a log
line, an error, a file name or path (a path can carry personal data), a
setting or a destination's configuration. A restore reports nothing this
way.

**Each page stops on its own.** The Backups page stops its 3-second read
after an hour of one backup; the **Log** tab stops and says "This page
stopped checking for new lines. Reload it to follow the backup again." A
message about the backup starts either one again, on a clustered node.

**For overlay and plugin developers.** The message is
`{:kiln_backup_progress, 1, payload}` on the topic `"backups:progress"`
(`KilnCMS.Backups.Progress.topic/0`, subscribe with
`KilnCMS.Backups.Progress.subscribe/0`). `payload` always has the keys
`chain`, `stamp`, `run`, `step`, `part`, `phase` and `percent`, any of
them `nil`: an announcement of a run change carries only `chain`, `stamp`
and `run`, and that of a backup's end only `chain` and `stamp`. Every
message is sent after the write it announces commits, and a rolled-back
write sends none. Treat it as a hint to re-read through
`KilnCMS.Backups.in_flight/1` or the run, and ignore a version other than
`1`: a later release adds keys or bumps it. The topic is instance-wide,
so filter by the chain or run you care about.

**What can go wrong.**

- **The page lags by up to 3 seconds on one node and not another.** That
  node is not clustered with the one running the step. Check that the nodes
  use long names and see each other
  ([Optional infrastructure](deploy.md#optional-infrastructure)); nothing else is
  wrong, and the page still follows the backup.
- **An open Backups page never shows a backup that started elsewhere.** The
  page reads nothing while no backup runs, so on an unclustered node it
  finds out only when it is reloaded.
- **The bar sits still.** One step is taking a long time; the strip's step
  label says which. The server log and the **Log** tab say what happened
  once that step ends.
- **The strip reads "Working", with no bar.** The backup is on a step this
  release doesn't know, one a later release added: you rolled back from
  that release, or a rolling deploy to it is under way. This node leaves
  the step to a node that knows it. After a full rollback the backup holds
  the lock for about an hour and then gives it up, and its row reads
  `Running` until the stale-run check fails it
  ([Rolling back past a new backup step](releasing.md#rolling-back-past-a-new-backup-step)).

### Back up while another backup runs

**Back up now** stays enabled while a backup runs. Platform admins only, like
the rest of the page. The help under the button sums up the rules below: "A
backup asked for while another runs waits for it; only one waits. A request of
a different kind, or a resume of a different backup, is refused until the
queue clears."

1. Open **Backups** (`/editor/backups`). While a backup runs, a strip below
   **Back up now** says which step it is on: "Starting a backup", "Dumping the
   database", "Planning the media archive", "Archiving media: part 2 of 5",
   "Checking the media parts", "Applying retention", "Copying off-site"
   ("Copying off-site (2 of 3: NAS)" with more than one destination) or
   "Finishing", with the backup's stamp. A re-send reads "Re-sending
   off-site (1 of 2: NAS)"
   ([Re-send a partly off-site backup](#re-send-a-partly-off-site-backup)). ("part 2 of 5" shows the total only on
   a node that has the backup's directory.) A bar under the stamp shows
   roughly how far it has got. The page follows the backup as it runs
   ([Follow a running backup](#follow-a-running-backup)).
2. Click **Back up now**. The page says "A backup is running; this one starts
   when it finishes." and the strip adds "1 queued (requested 2026-11-09 03:17
   UTC) · Database + Media", ending with what the queued backup covers (a
   queued resume doesn't say).
3. Click it again. The page says "A backup is running and another is already
   queued; that queued backup covers this request." The strip adds "1 later
   request folded into it". At most one backup waits; every later request of
   the same kind folds into it and is logged at `info`: "Backup request
   folded: a backup (manual) was asked for while one runs and another is
   queued; the queued backup covers it".
4. When the running backup ends (succeeded, failed or canceled), the queued
   one starts with a new stamp. Its log in History starts with "Started from
   the queue (requested at …); 1 later request(s) folded into it".

A **Resume** click queues the same way. Resuming the backup that is running
right now is refused: "That backup is running right now." A queued request
cannot be removed; cancel it once it has started.

**Only like folds into like (#2540).** A request folds into the queued one
only when the queued one does the same work:

| You click | A fresh backup is queued | A resume of the same backup is queued | A resume of another backup is queued |
|---|---|---|---|
| **Back up now** | Folds | Refused | Refused |
| **Resume** | Refused | Folds: "A backup is running and a resume of this backup is already queued; that queued resume covers this request." | Refused |

A refused request changes nothing: no backup is queued, no run appears in
History and the fold count stays the same. The page says what is queued, for
example "A backup is running and a resume of 20261101-101010 is queued after
it, so this backup was not queued. Try again once the queue clears." Click
again once the queued backup has started (the strip no longer shows "1
queued").

Folding them would lose work: a resume finishes the old backup's stamp, so a
fresh backup folded into it would never be taken, and a resume folded into a
fresh backup would never resume. In-app schedules (part of #2219) get the same
answer: a scheduled backup is never folded into a queued Resume. Its window
stays due and is asked for again every minute until the queue clears
([When a schedule fires](#when-a-schedule-fires)). The reasoning is in [ADR 0038](decisions/0038-a-backup-asked-for-while-one-runs-queues-and-only-like-folds-into-like.md).

**What the queued backup covers after a fold.** A request that folds into a
queued backup never leaves it covering less than either asked for:

| Queued | Folding in | The queued backup then covers |
|---|---|---|
| A fresh backup of some components | A fresh backup | Both requests' components (database-only and media-only make both) |
| A resume | A resume of the same backup | The queued resume's run's components (unchanged) |

Every other pairing is refused ([above](#back-up-while-another-backup-runs)),
so a resume never widens a queued fresh backup and a fresh backup never folds
into a resume, even one whose run covers the components it asks for.

### Cancel a running backup

A platform admin can stop an in-app backup that is running. Its files are kept
so it can be resumed later.

1. Open **Backups** (`/editor/backups`) as a platform admin.
2. Click **Cancel**, on the in-flight strip or on the `Running` row in
   **History**. There is none until the backup's row appears in History, and
   both the strip and the row drop it once the backup is finishing.
3. Confirm "Cancel this backup? Its files are kept, so it can be resumed
   later." (with "A queued backup will start next." when one is waiting).
4. The page says "Backup canceled. Its files are kept, so it can be resumed."
   The row reads `Canceled`, and its error and log "Canceled by a platform
   admin". Who canceled is in the instance security log (`backup_canceled`),
   not in the run.

What Cancel does:

- It cancels the backup's step jobs. A step that is running is stopped, and
  the `pg_dump`, `tar` or `rclone` it started is killed. The signal reaches
  the step's node through the database; a node that has lost the database
  stops the step itself instead (see
  [Several nodes and the backup lock](#several-nodes-and-the-backup-lock)).
- It releases the lock, so a queued backup starts next.
- It does **not** write `manifest.json`: the status panel keeps showing the
  last backup that finished.
- It keeps every file and `.work/<stamp>/`. **Resume** on the `Canceled` row
  continues from them, after a short wait (below). Retention does not delete a
  backup whose work directory still exists; the work directory is swept after
  three days, like any other.
- It records a **Backup canceled** event in the instance security log, which
  only platform admins can read (not in any site's log, #2541), with the
  backup's stamp and the step it was on
  ([security-events.md](security-events.md#the-instance-log)).

What can go wrong:

| Message | Meaning |
|---|---|
| "Too late to cancel: the backup is finishing." | The backup has reached its `finish` step and is about to succeed. |
| "That backup already finished." | It ended between the page loading and the click. |
| "Only a platform admin can cancel a backup." | Your account is no longer a platform admin. |
| "That backup can't be canceled." | Anything else, for example a run that is not an in-app backup. |

A **re-send** of a partly off-site backup has its own **Cancel**, on the
strip only; the run's plain Cancel is refused while one runs
([Re-send a partly off-site backup](#re-send-a-partly-off-site-backup)).

**Resume waits about two and a half minutes after a Cancel (#2538).** A node
that lost the database misses the Cancel, and stops its step only once it
has gone 90 seconds without a successful heartbeat. A resume that started sooner could run
beside that step: its file writes, its prune and each off-site upload it
starts are fenced, but an upload already on its way is not
([below](#what-a-step-that-outlives-its-cancel-can-write)). So for 150 seconds after the Cancel (counted from
the time the row was canceled), **Resume** on that row is refused with "That
backup was canceled moments ago. Resume it again in N seconds: a step on a
server that lost contact with the database may still be stopping." The button
stays; click it again when the time is up. The `Canceled` row's tooltip says
to wait about two and a half minutes.

- A resume that starts inside the window without a click (one queued
  earlier, or a start step Oban retries) waits inside its step instead, at
  most 180 seconds, and the run's log says "Waited N s after the Cancel
  before resuming".
- From a console, `KilnCMS.Backups.request/2` returns
  `{:error, {:canceled_recently, seconds}}`. A legacy `KilnCMS.Backups.Worker`
  job waits that many seconds and asks again.

The window is typically enough, not a guarantee. A heartbeat that hangs on a
half-open database connection waits out the database timeouts first, and so
stops its step later. The backup's files and its History row are protected
from such a step either way: it writes only under temporary names of its own,
and its renames into place are refused (#2819). What still depends on the
window is its off-site copy and its prune
([below](#what-a-step-that-outlives-its-cancel-can-write)).

### Cancel a resume that is waiting to start

A resume holds the backup lock from the moment it is requested, but its
`start` step can wait before it picks the backup up again: up to about an hour
for [the server that has the backup's files](#several-nodes-and-the-backup-lock)
(and up to 30 minutes more if the start was waiting in that directory's
queue when the server stopped,
[Jobs left in a directory queue](#jobs-left-in-a-directory-queue)),
or up to three minutes for a step of the canceled backup to stop
([above](#cancel-a-running-backup)). New and scheduled backups queue behind it
all that time. A platform admin can cancel it (#2816).

1. Open **Backups** (`/editor/backups`) as a platform admin. The in-flight
   strip shows the backup's stamp and what the resume waits for, with a
   **Why?** link to this section (#3030):

   | Strip label | The resume is waiting for |
   |---|---|
   | "Waiting for the server that has this backup's files" | The node whose backup directory the run records or, for a copy of the backup's `.work/<stamp>/` on another host, the source host to stop beating for 180 seconds ([why](#several-nodes-and-the-backup-lock)). Other nodes keep putting the step back, or the start waits in that directory's own queue ([Which node runs a step](#which-node-runs-a-step)). |
   | "Waiting: this backup's record couldn't be read" | The run's row to be readable on a node that has a copy of the backup's files: the row says where the files belong, so the copy waits rather than guess (#3091). Each attempt waits about 10 minutes, then fails with `:run_unreadable`; check the server log for "couldn't read where its files are". |
   | "Waiting for the canceled backup's step to stop" | The window after the backup's Cancel to pass. |
   | "Starting a resume" | Nothing the page can name: its start step is about to run, or is running. |

2. Click **Cancel** on the strip. The History row has no **Cancel** while the
   resume waits; the strip's is the one that stops it.
3. Confirm "Cancel this resume? The backup stays as it was, so it can be
   resumed later." (with "A queued backup will start next." when one is
   waiting).
4. The page says "Resume canceled. The backup stays as it was, so it can be
   resumed later." The strip shows the queued backup, if there was one, or
   disappears.

What happens to the backup:

- The resume's start job is canceled and the lock released, so a queued
  backup starts next.
- The History row keeps its status, `Failed` or `Canceled`, and its
  **Resume** button. Its error reads "Resume canceled by a platform admin
  before it started" above the original error, and its log gains the same
  line. A second canceled or refused resume replaces that line rather than
  adding another. A canceled backup's 150-second wait still counts from its
  original Cancel.
- A row still `Running` from an attempt that stopped (one the resume was
  about to take over) becomes `Failed`, with the same line above
  "Interrupted: the job was killed or the node stopped".
- Nothing on disk changes: `.work/<stamp>/` and the files already written
  stay.
- The instance security log records a **Backup canceled** event with the
  backup's stamp, `step` `start` and `resume` `true`
  ([security-events.md](security-events.md#the-instance-log)). Your email is
  in that event, not on the History row.
- From a console, `KilnCMS.Backups.await(chain)` on the resume's chain
  returns `{:error, :no_run}`: the chain ended without re-opening a run.

What can go wrong:

| Message | Meaning |
|---|---|
| "The resume started meanwhile. Cancel it again to stop the backup." | The resume picked the backup up before your click landed. It is a running backup now; its **Cancel** is on the strip and the row. |
| "The backup changed meanwhile. Try again." | Something else wrote the backup's row between the page loading and the click. The page has been refreshed. |
| "Only a platform admin can cancel a backup." | Your account is no longer a platform admin. |
| "That resume can't be canceled." | Anything else, for example no resume of this backup is waiting any more. |

The same action from a release console, as a platform admin (the backup
system actor is refused):

```bash
bin/kiln_cms rpc 'admin = KilnCMS.Accounts.get_user_by_email!("admin@example.com", authorize?: false); {:ok, run} = KilnCMS.Backups.get_run_by_stamp("20260805-031700", actor: admin); {:ok, run} = KilnCMS.Backups.cancel_run_resume(run, actor: admin); IO.inspect(run.status)'
```

The plain `KilnCMS.Backups.cancel_run/2` is refused while the resume waits
("a resume of this backup is waiting to start; cancel the resume instead"),
and changes nothing: marking the row canceled would not stop the resume
([#3028](https://github.com/The-Verscienta/kiln_cms/issues/3028)).

A fresh backup (not a resume) can also wait at its `start` step, for up to
three hours, while a legacy `KilnCMS.Backups.Worker` job still runs on a node
from an older release during an upgrade. The strip shows "Starting a backup"
with no **Cancel**: it has no History row yet. Let the old job finish.

### Several nodes and the backup lock

The lock is held by a step job on some node. If that node stops, its step must
not hold every later backup for ever, and two nodes must never write the same
backup's files at once. Three things keep both true. The reasoning is in [ADR 0039](decisions/0039-a-backup-steps-node-is-judged-by-a-heartbeat-on-the-database-clock-and-a-superseded-step-is-fenced.md).

A **re-send** of a partly off-site backup
([above](#re-send-a-partly-off-site-backup)) holds the same lock with steps
of its own (`resend`, one per destination), and everything below applies to
it as to a backup's steps, with one difference: a re-send taken back with no
attempts left, or whose job ended, **stops** ("Re-send stopped: …" in the
run's log) rather than failing the backup. Its run stays `Succeeded`, and no
failure manifest is written for it, by a node of this release or of an
older one: its `.work/<stamp>/state.json` names its chain in a key no
backup step reads.

**A heartbeat on every node.** Every 30 seconds each node writes a beat to
`backup_node_beats`, timed by the database's clock, never the node's. It also
looks at the lock:

- A step on a node with no beat for 180 seconds, or on a node that has
  restarted since it took the step, is taken back: its job is canceled and
  requeued with the attempts it had left, under the same stamp, so it reuses
  every file already finished. The server log says "Backup step `<step>` of
  `<stamp>` was on node `<node>`, which stopped responding: requeued (job
  `<id>`)". With no attempts left the backup fails as "Interrupted: node
  `<node>` stopped responding". A `finish` step taken back stays finishing,
  so **Cancel** is still refused ("Too late to cancel") until it completes
  (#3012). During a rolling upgrade, a node still on an older release that
  takes back a finish step drops that state until the replacement step marks
  it finishing again, and a Cancel in that gap is accepted.
- A step whose job ended without handing over (its last attempt timed out
  after 2 hours, or the job was discarded or deleted) fails the backup as
  "Interrupted: the backup's step job ended without finishing its step", and
  the lock is released.
- Either way, a `finish` step that had already closed the run is completed,
  not failed ([When a step is interrupted](#how-an-in-app-backup-runs-2218)).
- A node with no successful beat for 90 seconds stops its own backup steps
  before the others take them over. That covers a node that lost the
  database, and also one whose heartbeat is stuck, for example on a
  `BACKUP_DIR` mount that hangs (#2848). The stop is made by a watchdog
  process of its own (`KilnCMS.Backups.Fence`) that does no file or database
  work: every 5 seconds it checks how long ago the heartbeat last beat, so it
  fires within 5 seconds of the 90 even while the heartbeat waits on a hung
  directory. The server log says "Backup heartbeat: no successful beat for
  N s; stopping N backup step(s) on this node before another node takes them
  over". It counts from the end of the last successful beat, so a heartbeat
  that is only slow can trip it too: the next beat starts 30 seconds after
  the previous round (beat, sweep and prune) ends, and a round that takes
  more than about a minute stops this node's steps. While no beat succeeds,
  it stops every step that starts on the node, every 5 seconds. If the
  watchdog itself restarts, it counts from its own start.
- A node that missed a Cancel or a take-back while it couldn't reach the
  database (it got the connection back before the 90 seconds were up, say)
  stops that step after its next successful beat: it looks up the job of each
  backup step it runs, and stops the step whose job is `cancelled`,
  `completed` or `discarded`. The server log says "Backup heartbeat: stopping
  N backup step(s) whose job was canceled or has ended, a signal this node
  missed while it couldn't reach the database". A job row that is missing
  stops nothing: a failover to a lagging standby, or a database restore, can
  lose the row of a step that is legitimately running. That step is left to
  the 90-second self-fence and the lock.

**Recording an interrupted backup doesn't hold up the heartbeat (#3078).**
Once a take-back with no attempts left, a step whose job ended, or a step
stranded in a directory queue has released the lock, the run is failed at
once, from what its row holds. What is left reads and writes `BACKUP_DIR`:
the failure manifest, a re-send's work directory, and all of an interrupted
`finish` step's record, since whether it had in fact finished is read from
the manifest. That runs in a background task, so on a hung mount the
heartbeat keeps beating, and a backup request that swept first doesn't wait
on it. The tasks run one at a time, so a hung directory holds one blocked
task, and up to 20 more wait behind it in order.

- **A late record never touches a newer backup.** The failure manifest is
  put in place, and a work directory removed, only while the lock is still
  as the interrupt left it: free, or held by the backup it promoted from
  the queue while that backup's start step hasn't run yet (and it isn't a
  resume of the same backup). That is checked under the lock right before
  the rename; the failure manifest is also skipped when `manifest.json`
  already names a later backup. A backup that has used the lock since keeps
  its files, and its own manifest. A finished backup whose `.work/<stamp>`
  a late record wasn't allowed to remove keeps it until the sweep of work
  directories older than three days; the `.good` and `.hold` markers keep
  naming the newer backups meanwhile.
- **The run gets what its row missed.** On the node with the backup's
  `state.json`, the record adds what that file holds that a best-effort run
  write missed (its files, log lines and destinations) to the failed run,
  unless something wrote the run after it failed (a refused resume's note,
  a Cancel, retention marking files pruned): that write stays, and the
  log says the state wasn't added.
- **A `finish` record that runs late may not be able to decide.** Whether
  an interrupted `finish` had finished is read from `manifest.json`. When
  that already names a later backup, the record can't tell: it leaves the
  run as it is, with a warning, and the stale-run check fails it if it is
  still `Running` (below).
- **A node whose record hangs stops sweeping.** While one of its tasks has
  run for more than a minute, its heartbeat skips the lock sweep (take-backs,
  ended jobs, stranded steps). Another node's heartbeat sweeps instead, when
  its own records aren't stuck too, and a backup request on any node still
  sweeps first. On a shared `BACKUP_DIR` that hangs for every node, the
  sweep then happens only when a backup is requested, until the directory
  answers again.
- **An interrupted `finish` whose record is dropped** (the wait is full)
  reads `Running` until the stale-run check fails it as "Interrupted: the job
  was killed or the node stopped", about 2 hours 15 minutes after its last
  update. Only then can it be resumed. Any other step's run is already
  failed; a dropped record only leaves its failure manifest unwritten, or a
  re-send's work directory in place.

| Log line | Level | Meaning |
|---|---|---|
| "Backup `<stamp>`: the interrupt record has taken more than 60 s (a hung BACKUP_DIR?). Records of other interrupted backups wait behind it, and this node's heartbeat skips the lock sweep." | warning | The directory isn't answering. Once per task. |
| "Backup heartbeat: an interrupt record on this node has run for over a minute (a hung BACKUP_DIR?), so this node's heartbeat skips the backup lock sweep until it finishes; other nodes' heartbeats and backup requests still sweep" | warning | Once, when this node stops sweeping. |
| "Backup heartbeat: the interrupt records here caught up; sweeping again" | info | Once, when it sweeps again. |
| "Backup `<stamp>`: the interrupt record finished after N s" | info | That slow task finished. |
| "Backup `<stamp>`: its failure manifest was not written: another backup has used the backup lock since it was interrupted, or the manifest names a later one" | info | The record ran late; the newer manifest stays. |
| "Backup `<stamp>`: its work directory was left in place: another backup has used the backup lock since it was interrupted. The sweep of work directories older than three days removes it; the markers keep naming the newer backups meanwhile." | info | The record ran late; the newer backup's work directory stays (above). |
| "Backup `<stamp>`: its finish was interrupted, and the manifest already names a later backup, so whether it had finished can't be told. Its run is left as it is; the stale-run check fails it if it is still running." | warning | A late `finish` record (above). |
| "Backup `<stamp>`: dropped from the interrupt records, 20 are waiting behind one that has run for N s (a hung BACKUP_DIR?). …" | error for a `finish`, else warning | The wait is full. The rest of the line says what is left undone (above). |
| "Backup `<stamp>`: the interrupt record crashed: …" | error | The task failed; the next one runs. |

A resume's start, which has no stamp on the lock yet, is named "the resume
of `<stamp>`" in these lines and in the take-back lines above.

The same checks run before every backup request, so a stopped node's backup
never makes a request queue behind it for good. The heartbeat is on by
default (`config :kiln_cms, KilnCMS.Backups, heartbeat?: true`). Leave it on:
it is off only in the test build. With it off, a stopped node's step is never
reclaimed and holds the lock until Oban's Lifeline rescues it (about 3 hours)
or a platform admin cancels it. The self-fence's watchdog starts only with
the heartbeat.

**Node names must be unique.** A beat is keyed by the Oban node name: the
Erlang node name when the release runs distributed (`kiln_cms@<hostname>` by
default), else `DYNO`, else the hostname. Two nodes with the same name (say,
replicas given one fixed `hostname:`) overwrite each other's beat, and a step
can be taken from a node that is still running it. The server log then reports
"Backup heartbeat: another node is beating as …".

**Each backup directory has an id.** `<BACKUP_DIR>/.kiln-dir-id` (mode 0600)
holds a random id, created the first time a node starts a backup there, or
earlier by the node's heartbeat when the
[last-good marker sync](#the-last-good-marker) is on and the directory already
holds backups. It is written to a temporary file, synced, and hard-linked into
place, so no node ever reads an empty or half-written id, and two nodes racing
on a shared volume settle on the first one linked. (On a filesystem without
hard links it is created in place with an exclusive create instead.) The
temporary file is `.kiln-dir-id.<uuid>.tmp`, removed a moment after the link;
one left behind by a node stopped in between is removed once it is an hour
old ([Temporary files](#temporary-files-and-the-trash-directories)). Every
step after `start` runs only on a node that reads the same id:

- **One shared volume** mounted on every node: every node reads the same id,
  so any node runs any step.
- **A `BACKUP_DIR` per host**: the backup's steps stay on the host whose
  directory its `start` wrote to. Each host runs an Oban queue named for its
  directory, `backup_dir_<id>`, and only that host fetches from it, so a
  step goes there and no other node picks it up
  ([Which node runs a step](#which-node-runs-a-step), #2845). A step that
  lands in the shared `backup_steps` queue first is moved there by the first
  other node to fetch it, without spending an attempt. Only when no node
  runs the directory's queue (a node on an older release, or Oban's notifier
  down) does the old rule apply: another node that picks up a step waits 30
  seconds and puts it back, up to 20 times (about 10 minutes) per attempt,
  then fails the attempt (`:backup_dir_elsewhere`), which uses one of the
  four. If that host is gone, the backup ends up failed: for a step waiting
  in the directory's queue, once it has waited there 30 minutes and no node
  reports the directory
  ([Jobs left in a directory queue](#jobs-left-in-a-directory-queue)), or,
  for a step taken back from the host or still in `backup_steps`, once its
  attempts have waited (about an hour). Take a new one.
- **A copied backup directory** (restored onto a new host, or cloned) carries
  the old host's id. Delete `.kiln-dir-id` on the copy, or leave it out of the
  copy (`rsync --exclude .kiln-dir-id`), so it gets its own. A backup whose
  `.work/<stamp>/` came along with the copy can be resumed there once the
  host it was copied from has stopped (**A resume runs on the host that holds
  its directory**, below).

Why each step runs where its backup directory is, and the bounded wait, is argued in [ADR 0040](decisions/0040-a-backup-chain-runs-where-its-backup-directory-is-routed-by-kiln-dir-id-with-a-bounded-snooze.md);
why the directory's own queue replaced that wait, in
[ADR 0070](decisions/0070-a-directory-pinned-backup-job-runs-from-a-queue-named-for-its-directory-which-the-nodes-reporting-it-start.md).

**A resume runs on the host that holds its directory (#2539, #2817).** The
Resume button shows only on a node that can see the backup's `.work/<stamp>/`.
Each run records the id of the directory its files are in (its `dir_id`, set
when it starts and again each time it is resumed). The resume's `start` step
runs on:

1. **The node that reads the run's recorded id** in its `.kiln-dir-id`, files
   or not. If `.work/<stamp>/state.json` is gone from that directory, the
   resume is refused there, visibly: "Resume refused: its work files
   (.work/`<stamp>`/state.json) are not on the server that picked it up".
2. **A node with a readable `.work/<stamp>/state.json` of its own, only when no
   live node reports the recorded id.** Live means a heartbeat in the last
   180 seconds, on the database's clock: the threshold at which a stopped
   node's step is taken back. So a copy of the directory, or one given a new
   `.kiln-dir-id`, resumes only once the host it came from has stopped. The
   resume then records the copy's directory as the run's `dir_id`, and its
   later steps run there.
3. **Nowhere else.** Any other node that picks up the start moves it to the
   queue of the run's directory when a node runs that queue, and otherwise
   waits 30 seconds and puts it back. A run whose directory no running node
   reports keeps this wait, so a copy of the directory can still take the
   start once the source host has stopped.

While the source host runs, the copy waits; the source host takes the start
and either resumes the backup or refuses it as above. A source host whose id
read is held up by a hung mount (beats report no id then, see
[The backup-directory id read](#the-backup-directory-id-read-2848)) still
counts as live: each beat also reports the last id it read, until a read
finds no id file. A source host that restarts starts from the last id its
previous beat reported, when that beat is under 180 seconds old (#3091), so
a first read that hangs after a restart doesn't let a copy resume either.
One gap remains: a source host that was down for more than 180 seconds, and
whose first id read after it comes back hangs, reports no id, so a copy
elsewhere can resume while it runs.

The start waits, rather than trust the copy, in three more cases:

- the `state.json` in the copy can't be read or parsed: it counts as no copy;
- the node heartbeats can't be read: the start waits, and logs why;
- the run's own row can't be read on a node with a copy: the start waits
  too, and each attempt that uses up its 20 waits fails with
  `:run_unreadable`. A node with no copy starts the resume anyway, and the
  resume is refused there if the files are not there either.

A run with no recorded id (imported from cron, or last run before #2539) is
resumed by whichever node picks it up, and records an id when it does.

When a node that reads the run's recorded id runs that directory's queue,
the start is moved there and waits for that node, without counting against
the limit below ([Which node runs a step](#which-node-runs-a-step)). Without
one, a node that is not allowed to start the resume puts it back up to 20
times per attempt, like every other step, across the job's four attempts and
the 1-, 5- and 15-minute pauses between them. When the last attempt has
waited too, the resume is given up:

- the lock is released, and a queued backup starts;
- the History row keeps its status and its **Resume** button, and reads
  "Resume refused: no server with its backup directory (id `<id>`) picked it
  up; every attempt waited about 10 minutes for one", above its original
  error. A resume whose run couldn't be read ends instead when the lock's
  reap finds its job gone, and the row reads "Resume refused: Interrupted:
  the backup's step job ended without finishing its step".

That is about an hour in which the resume holds the lock, and a backup asked
for meanwhile [queues behind it](#back-up-while-another-backup-runs): the price of not refusing a resume just
because the wrong nodes happened to pick it up first. Bring the host with the
files back, wait for the give-up, or
[cancel the resume](#cancel-a-resume-that-is-waiting-to-start) to let other
backups run. To resume from a copy while the source host still runs, stop
the app on the source host: the copy can take the start 180 seconds after its
last beat.

**180 seconds here, 10 minutes for the marker sync.** The
[last-good marker sync](#the-last-good-marker) routes to every directory a
node reported in the last 10 minutes (600 seconds). The two windows answer
different questions. The marker sync asks where a sync might still be picked
up, and a host that missed a few beats is worth a sync job that waits for it.
A resume asks whether the source host might still be writing to its copy of
the backup, and that is the question the backup lock answers at 180 seconds,
when it takes a stopped node's step back. A longer window would only keep a
copy waiting after the lock already treats the source host as gone. Routing
a job into a backup directory's queue uses 180 seconds too, for the marker
sync's jobs as well: a directory whose node beat 5 minutes ago still gets a
queued sync, but it waits in `default` on the 30-second put-backs rather
than in a queue no running node may fetch.

**During a rolling deploy** a node still on the previous release keeps the
old rule: a copy of the files there resumes at once, whether or not the
source host is alive. The new rule holds once every node runs this release.

What the server log says:

| Log line | Level | Meaning |
|---|---|---|
| "Backup resume of `<stamp>`: couldn't read the node heartbeats (…); waiting for the server with its backup directory (id `<id>`) rather than resuming from the files here" | warning | This node has a copy of the files but can't tell whether the source host is alive, so it puts the start back. If it lasts, the give-up names the directory id; this line says why no copy took over. |
| "Backup resume of `<stamp>`: couldn't read where its files are (…); waiting rather than resuming from the files here" | warning | The run's row can't be read on a node with a copy, so it puts the start back. Check the database connection. |
| "Backup resume of `<stamp>`: couldn't read where its files are (…); starting it here" | warning | The run's row can't be read on a node with no copy. The start runs, and refuses the resume if the files are missing here too. |

**The lock is a Postgres advisory lock.** Every decision about the chain
(a request, a hand-over, a take-back, a Cancel, a step's rename of a file
into place) runs in
a transaction that first takes `pg_advisory_xact_lock` on one fixed key, then
reads the single row of `backup_locks`. The advisory lock is what keeps two of
them apart; the row records which chain, step and job hold the backup.

**Pool size.** The `backup_steps` queue runs one job at a time on each node,
and so does the node's backup directory queue. If you size `POOL_SIZE` as
the sum of queue limits plus web traffic ([performance.md](performance.md)),
add two. A queue the node has paused, for a directory it no longer reports,
fetches nothing.

**Cron is not locked.** `scripts/backup.sh` runs outside the application and
does not take the lock, so a cron backup and an in-app backup can run at the
same time. They write different stamps; schedule them apart to keep the load
down.

**Downloads.** A backup's files are downloaded from the node whose backup
directory holds them. A download link made on one node and answered by
another is refused with `409`; route `/editor/backups*` to one node, or share
`BACKUP_DIR` ([Download the files of a backup](#download-the-files-of-a-backup)).

### Which node runs a step

A backup step after `start`, a resume's `start`, a re-send's steps (#2949)
the last-good marker sync's per-directory job, and the job that puts a
[hold's](#the-marker-a-hold-puts-on-its-backup) `.keep` on its backup must
each run on a node that has the backup directory. Each backup directory has an Oban queue of its own,
`backup_dir_<id>`, named for its [`.kiln-dir-id`](#several-nodes-and-the-backup-lock),
and only the nodes that read that id run it (#2845):

- **Each node's heartbeat starts its directory's queue**, on that node only,
  one job at a time, after a beat that reported the id. Nothing to add to
  Oban's `queues:` list: the queue is started at runtime, and again by the
  first beat after a restart.
- **It advertises the queue once it runs.** The next beat records it in
  `backup_node_beats` (`dir_queue`, with the node's boot id in
  `dir_queue_boot_id`). A brand-new directory is advertised one or two beats,
  30 to 60 seconds, after its id is first read.
- **A job goes to the queue only while a live node advertises it.** Live is
  a beat in the last 180 seconds, on the database's clock, from the boot that
  wrote the advertisement. The chain inserts its next step straight into the
  queue then. A step in `backup_steps` (every `start`, a step taken back from
  a stopped node, or one queued before a node advertised) is moved there by
  the first node without the directory that fetches it: the same job, with no
  attempt spent. The marker sync's per-directory job and the hold's `.keep`
  job do the same from `default`.
- **Otherwise the job keeps the 30-second put-backs** of earlier releases:
  in `backup_steps` (or `default` for the marker sync and a hold's `.keep`),
  up to 20 per attempt.
  That is what happens while a node on an older release has the directory,
  while Oban's notifier is down (below), and for a resume whose directory no
  running node reports.
- **A queue is paused, never stopped.** When a node's id read gives another
  id (the directory was replaced or remounted), the old directory's queue is
  paused at once. When reads give no id (a hung or missing mount), it is
  paused after 180 seconds. A paused queue lets its running job finish and
  fetches no other; it is resumed when the id comes back. Each beat checks
  the queues it paused and pauses again one that runs.
- **A queue paused by something else stays paused.** The heartbeat resumes
  only a queue it paused itself. One paused by an operator, or by
  `Oban.pause_all_queues(Oban)` (the demo reset uses it), is left paused and not
  advertised, so its jobs take the put-backs until it runs again. Which
  queues the heartbeat paused is kept apart from the heartbeat process, in
  a table that lives as long as the app on that node (#3095), so a
  heartbeat that crashes and restarts still resumes its own pause when the
  id comes back. A restart of the app clears the table along with the
  queues themselves.
- **The marker sync and a hold's `.keep` job share the queue**, one job at a
  time, so either can wait behind a long backup step there. The job that
  removes a hold's `.keep` doesn't use it. It stays in `default`, and tries
  again every 30 seconds for a day until a node with the directory takes it.

**It needs Oban's notifier.** Starting, pausing and resuming a queue are
signals through Oban's Postgres notifier (`LISTEN`/`NOTIFY`, the
`notifier: Oban.Notifiers.Postgres` in `config/config.exs`). A database
connection that can't hold a `LISTEN`, such as one through a pooler in
transaction mode, never delivers them. The heartbeat checks that the queue
really runs before it advertises it, so nothing is routed to a queue that
didn't start: those jobs take the put-backs, and three beats after the
first try the server log warns once and
`[:kiln_cms, :backups, :dir_queue, :start_failed]` fires.

To switch the queues off and keep every job on the put-backs:
`config :kiln_cms, KilnCMS.Backups, dir_queues?: false`. It defaults to the
heartbeat's own switch, `heartbeat?:`. There is no reason to turn it off
on a working deployment.

What the server log says:

| Log line | Level | Meaning |
|---|---|---|
| "Backup directory queue `backup_dir_<id>`: running on this node" | info | The queue started here. The next beat advertises it. |
| "Backup directory queue `backup_dir_<id>`: paused on this node, whose backup directory now has another id" | info | The node's id read now gives another id. |
| "Backup directory queue `backup_dir_<id>`: paused on this node, whose backup directory has given no id for 180 s" | info | The directory has been unreadable or missing its id for 180 seconds. |
| "Backup directory queue `backup_dir_<id>`: resumed on this node" | info | The id is back. |
| "Backup directory queue `backup_dir_<id>` hasn't started on this node after 3 tries (is Oban's notifier working?). This node doesn't advertise it, so jobs for its backup directory stay in backup_steps and snooze until a node with the directory picks them up." | warning | The start signal hasn't arrived. Once per queue until it starts. Check that the app's database connection can `LISTEN`. |
| "Backup heartbeat couldn't manage its backup directory's queue: …" | warning | Starting, pausing or checking the queue raised. The beat goes out without advertising a queue; the next tick tries again. |

The `[:kiln_cms, :backups, :dir_queue, …]` telemetry events are in the
table under [How an in-app backup runs](#how-an-in-app-backup-runs-2218).

### Jobs left in a directory queue

A job in a backup directory's queue runs only when a node with that
directory runs the queue. Each heartbeat (every 30 seconds) sweeps the jobs
that have waited there 5 minutes or more, judged on the database's clock;
the backup steps are swept before every backup request too:

| What the heartbeats show | After | A backup step | A resume's `start` | A marker sync, or a hold's `.keep` job |
|---|---|---|---|---|
| A live node reports the directory, none advertises its queue (paused, or not started) | 5 minutes in the queue | Moved back to `backup_steps`, same job, due now | Moved back to `backup_steps` | Canceled |
| No node has reported the directory for 180 seconds | 30 minutes in the queue | **The backup fails** (below) | Moved back to `backup_steps`, where the 20 put-backs per attempt decide | Canceled |
| A live node advertises the queue | never | Left: it runs when the queue gets to it | Left | Left |

A node reports a directory through its beat's current id or the last id its
read gave, so a host whose `BACKUP_DIR` mount is only stuck still counts.

A backup that fails this way has its step's job canceled, the lock released
and the queued backup, if any, started. Its History row is `Failed` with
"Interrupted: no server with its backup directory (id `<id>`) picked up the
`<step>` step for 30 minutes". Bring the host back and **Resume** it, or take
a new backup. A step job left in a directory queue after its backup moved on
is canceled in either of the first two rows.

What the server log says:

| Log line | Level | Meaning |
|---|---|---|
| "Backup step `<step>` of `<stamp>` waited 30 minutes for a server with its backup directory (id `<id>`), and none is running: the backup failed and the lock was released" | error | The second row, for a step. |
| "Backup step `<step>` of `<stamp>` moved back to backup_steps: the servers with its backup directory (id `<id>`) don't run its queue" | warning | The first row ("of the resume of `<stamp>`" for a resume's start, #3095). Look for a paused queue, or the start warning above, on the node with that directory. |
| "Backup step start of the resume of `<stamp>` moved back to backup_steps: no server with its backup directory (id `<id>`) is running" | warning | The second row, for a resume's start. It names the stamp it resumes, since the lock has no stamp of its own until the start runs (#3095). |
| "Backup step job `<id>` was left in `backup_dir_<id>` after its backup moved on: canceled" | warning | A stray job, cleaned up. |
| "Backup stranded-step sweep skipped: couldn't read the node heartbeats (…)" | warning | Nothing was moved or failed this time; the next sweep tries again. |
| "Backup stranded-step sweep failed: …" | warning | The sweep raised; the next one tries again. |
| "Backup last-good marker sync for backup directory `<id>` gave up: no node with that directory picked it up" | warning | A marker sync was canceled, once per directory per sweep. The next slot queues another. |
| "Backup hold .keep pin for backup directory `<id>` gave up: no node with that directory picked it up" | warning | A hold's `.keep` job was canceled, once per directory per sweep, or ran out of put-backs in `default`. Its claim is refused ([When a hold goes wrong](#when-a-hold-goes-wrong)), and another claim queues another job. |
| "Backup heartbeat couldn't sweep the stranded marker syncs: …" | warning | The marker sync sweep raised; the next tick tries again. |
| "Backup heartbeat couldn't sweep the stranded backup hold pins: …" | warning | The same, for the jobs that make holds' `.keep`. |

Each moved-back or failed backup step also emits
`[:kiln_cms, :backups, :lock, :stranded]` (`outcome` `:moved_back`,
`:returned` or `:interrupted`).

### Rolling back past backup directory queues

A release from before #2845 never runs a `backup_dir_<id>` queue. A step
waiting in one when you roll back never runs there, and that release
neither takes it back (it takes back only a running step) nor fails the
backup (its job hasn't ended), so the backup holds the lock, and every
backup queued behind it, until a platform admin cancels it.

**Before rolling back, cancel the running backup or let it finish.**
Pause the in-app schedules for the length of the rollback if one could
fire. To check that nothing is waiting in a directory queue:

```sql
SELECT id, queue, worker, state
FROM oban_jobs
WHERE queue LIKE 'backup_dir_%'
  AND state IN ('available', 'scheduled', 'retryable', 'executing');
```

No rows: the rollback is safe for backups. If you rolled back with a
backup still waiting there, cancel it on the Backups page. Its job stays
in `oban_jobs`, harmless, until you roll forward again. A marker sync left
in such a queue is also harmless: the next slot queues a new one in
`default`.

The migration's two `backup_node_beats` columns stay after a rollback; the
older release doesn't read them.

**During a rolling deploy**, a node on the older release:

- never advertises a queue, so its directory's jobs keep the put-backs in
  `backup_steps`;
- whose node name is reused by a node of this release, or the other way
  round, carries a new boot id, so an advertisement left by the other is
  ignored;
- cancels only the steps in `backup_steps`. Its **Cancel** of a backup
  whose step waits in a directory queue still cancels the run and releases
  the lock, and the step cancels itself when it runs (or the sweep cancels
  it); a step already running there stops at its next fenced call
  ([What a step that outlives its Cancel can write](#what-a-step-that-outlives-its-cancel-can-write)).

Finish the rolling deploy before you start, cancel or resume a backup.

### The backup-directory id read (#2848)

Every beat reports the id in `<BACKUP_DIR>/.kiln-dir-id` (and, with the
[last-good marker sync](#the-last-good-marker) on, creates it in a directory
that holds backups). On a hard-mounted NFS export that stops answering, that
read blocks, and before #2848 it blocked the whole heartbeat with it, its
self-fence included. Now:

- **The read runs in a task of its own**, which the heartbeat waits on for
  at most 5 seconds. A read that takes longer is left running, and the beat
  goes out without an id.
- **While it is held up, every beat reports no id.** The directory is hung,
  so the last-good marker sync stops routing to this node until it answers.
  The heartbeat starts no second read until the first one ends (a process
  blocked on a hung mount can't be killed, so one per tick would pile up).
  Once it ends, the next beat reads the id afresh. An error raised while the
  heartbeat waits on the read doesn't lose track of it: the read stays the
  one in flight, and its late answer is used as usual (#3609). Before 1.15
  such an error let the next tick start a second read beside the first, and
  an error after the answer could leave a finished read tracked, so the node
  beat with no id until the heartbeat restarted.
- **Each beat also reports the last id it read** (`last_dir_id`, #2817),
  kept while a read is held up, crashes or can't start. Only a resume's
  start uses it, so a copy of the directory elsewhere doesn't resume while
  this host is alive but its read is stuck
  ([Several nodes and the backup lock](#several-nodes-and-the-backup-lock)).
  The marker sync routes by the current id only. A read that finds no id
  file clears it. A node that restarts takes it from its own last beat when
  that beat is under 180 seconds old (#3091), and otherwise has none until
  its first read answers.
- **The beat always goes out.** A read that crashes, or that answers with
  something other than an id or an error, is logged and the beat reports no
  id.
- **At most four reads run on a node at once.** If heartbeats restarted on a
  hung mount have left four stuck, a tick starts none and beats with no id.

What the server log says:

| Log line | Level | Meaning |
|---|---|---|
| "Backup heartbeat: reading the id of the backup directory `<dir>` has taken more than N s (a hung mount?). Beating with no id, so the last-good marker sync stops routing here; no other read starts until this one finishes." | warning | A read passed the 5-second wait. Once per stall. |
| "Backup heartbeat: the backup-directory id read of `<dir>` finished after N s" | info | The stalled read ended. The next beat reads the id again. |
| "Backup heartbeat couldn't start the backup-directory id read: … (earlier reads of `<dir>` are still hung?). Beating with no id." | warning | Four reads are already stuck. Once, until a read starts again. |
| "Backup heartbeat: the backup-directory id read failed, beating with no id: …" | warning | The read raised, exited, or gave an unexpected answer. |

Each beat that a read holds up also emits
`[:kiln_cms, :backups, :heartbeat, :dir_id_timeout]`, with measurements
`%{count: 1, waited_ms: ms}` (how long the read has run so far) and metadata
`%{node: node}` (the node's Oban node name). Alert on it: a node that emits it
for minutes has a backup directory that isn't answering, and anything else
that reads or writes it there, an in-app backup step included, waits on it
too.

The wait is `config :kiln_cms, KilnCMS.Backups, dir_id_timeout_ms: 5000`.
There is no reason to change it; the stall doesn't stop the self-fence,
which runs apart from the heartbeat
([Several nodes and the backup lock](#several-nodes-and-the-backup-lock)).

### The marker sync on a hung backup directory (#3079)

The [last-good marker sync](#the-last-good-marker) job reads the directory's
id, then syncs its markers, and both touch `BACKUP_DIR`. Before #3079 a job on
a node whose directory had stopped answering blocked in that read, holding
one of the Oban `default` queue's slots (10 by default) for as long as the
mount hung, and the heartbeat stopping its routing didn't free the jobs
already routed there. Now:

- **The job waits a bounded time.** Each piece of directory I/O runs in a
  task of its own, under `KilnCMS.Backups.MarkerSyncIO`. The job waits up to
  5 seconds for the id read (the heartbeat's `dir_id_timeout_ms`, the same
  setting) and up to 120 seconds for the sync. The sync's wait includes any
  wait for the backup lock behind another marker sync.
- **On a timeout the job gives up for the slot.** It logs a warning, emits
  the event below and fails with `{:error, :backup_dir_unresponsive}`, so its
  Oban slot is free again. The task is left running: a process blocked in a
  file operation on a hung mount can't be killed. If it finishes later, a
  line at info says how long it took, so a slow but healthy directory shows
  up as one.
- **A routed job whose id read times out snoozes**, as it does whenever the
  id isn't its directory's, so another node with that directory can still
  pick it up. After 20 snoozes it gives up as usual.
- **A scheduled job whose own id read times out** still queues the jobs for
  every other reported directory, then fails without syncing its own. An id
  read that crashes counts as no id, and that job syncs in place as before.
- **Only tasks a job gave up on are limited.** While two of them are still
  running, no job starts any more directory I/O: it logs a warning and fails
  with `{:error, :backup_dir_io_busy}` (a routed job snoozes instead). Each
  stuck task holds one of the VM's dirty I/O schedulers, which the
  heartbeat's id reads share. Jobs that were already waiting when the mount
  hung can each still leave one behind, so the count can go past two.
  Tasks a job is still waiting on are never "busy": the queue's concurrency
  bounds them.
- **The job's own timeout is both waits plus 60 seconds** (185 seconds by
  default), so a hung directory fails it with one of the reasons above
  rather than through Oban's timeout.

What the server log says:

| Log line | Level | Meaning |
|---|---|---|
| "Backup last-good marker sync: the id read of the backup directory `<dir>` took more than N ms (a hung mount?). Giving up for this slot; the id read is left running." | warning | The id read passed `dir_id_timeout_ms`. A routed job snoozes; a scheduled job queues the other directories' jobs and fails. |
| "Backup last-good marker sync: the marker sync of the backup directory `<dir>` took more than N ms (a hung mount?). Giving up for this slot; the marker sync is left running." | warning | The sync passed `marker_sync_io_timeout_ms`. The job fails; the next slot tries again. |
| "Backup last-good marker sync didn't start the id read of `<dir>`: 2 earlier ones it gave up on are still running (a hung mount?)" (or "the marker sync of") | warning | Two abandoned tasks are still stuck, so this job started none. |
| "Backup last-good marker sync: the id read of `<dir>` finished after N s more, after the job had given up on it" (or "the marker sync of") | info | An abandoned task ended, N seconds after the job stopped waiting. A task that ended abnormally reads "ended after N s more (`<reason>`)". |

Each timeout emits `[:kiln_cms, :backups, :marker_sync, :timeout]`, with
measurements `%{count: 1, waited_ms: ms}` (the wait that ran out) and
metadata `%{phase: :dir_id | :sync}`. Alert on it alongside the heartbeat's
`dir_id_timeout`: both mean the backup directory on some node isn't
answering.

Both waits are set under `config :kiln_cms, KilnCMS.Backups`:

```elixir
config :kiln_cms, KilnCMS.Backups,
  # The id read, shared with the heartbeat.
  dir_id_timeout_ms: 5_000,
  # The marker sync, backup-lock wait included.
  marker_sync_io_timeout_ms: 120_000
```

The defaults suit most deployments. Raise `marker_sync_io_timeout_ms` only if
a healthy directory's sync (import and marker writes on a slow volume) takes
longer than two minutes; the job's timeout follows it.

**Known limit: a sync stuck inside the backup lock keeps it.** The sync runs
under the backup lock (`Chain.with_lock/1`, a cluster-wide advisory lock in a
transaction). A task that blocks on the directory inside that transaction
keeps holding the lock and its database connection until the file operation
returns. Until then anything else that takes the backup lock, on any node,
waits for it until its query times out: other marker syncs, in-app backup
requests and steps, and the heartbeat's lock sweep on each tick. Bring the
directory back (or force-unmount it) to release the lock.

### What a step that outlives its Cancel can write

A step on a node that missed its Cancel or its take-back keeps running until
its node stops it ([above](#several-nodes-and-the-backup-lock)). Until then:

- **The backup's files**: it can't replace them. It writes `state.json`, the
  dump, each media part, the checksum sidecars, the media plan and
  `manifest.json` under temporary names tagged with its own job and attempt
  ([Temporary files and the trash directories](#temporary-files-and-the-trash-directories)),
  and renames each into place under the cluster-wide backup lock, only while
  its job still holds the lock. A step whose backup was canceled or taken back
  has its rename refused, removes its temporary file and stops there, writing
  nothing else (#2818, #2819). It can't delete the backup's files either: a
  step deletes only by moving the file aside under the same check.
- **The History row**: it can't write it. A step's progress, success and
  failure land only on a `Running` run that is still on that step's chain,
  so it can't overwrite a Cancel or the progress of a resume of the same run. The fence is argued in [ADR 0039](decisions/0039-a-backup-steps-node-is-judged-by-a-heartbeat-on-the-database-clock-and-a-superseded-step-is-fenced.md), and why History writes stay out of the lock transaction in [ADR 0045](decisions/0045-a-backup-run-write-never-shares-the-lock-transaction-except-cancel.md).
- **Prune**: it can't delete anything or move a marker. The `prune` step
  syncs the `.good` and `.hold` markers under the lock, only while its job
  still holds it, and deletes each backup by moving its files into the trash
  the same way. A prune whose backup was canceled or taken back deletes
  nothing more and stops (#3041).
- **Off-site**: it starts no upload. Before each file, the `offsite` step
  checks that its job still holds the lock, and stops when it doesn't, so it
  sends nothing more, and neither sweeps nor prunes that destination. A
  [Local destination](#let-backups-be-written-to-a-directory-on-this-server) copies each file under a
  temporary name tagged with the step's job and attempt and renames it into
  place under the lock, so a late copy never replaces the resumed backup's
  file. An S3 destination checks again just before it completes a multipart
  upload (#3041).
  **What is not fenced:** an upload already under way when the backup was
  canceled. An `rclone copy` (`BACKUP_RCLONE_REMOTE` or an rclone
  destination), a single-request S3 upload, or a plugin's upload runs to its
  end, and can land after a resume's own copy of that file. The wait after a
  Cancel ([above](#cancel-a-running-backup)) covers it.
- **A retry of the same job**: an earlier attempt can't write once a later
  one has started. A step's lease is its job and the attempt that last
  claimed it, so an earlier attempt that is somehow still running (an Oban
  retry after a timeout, or the job rescued by Oban's Lifeline after about
  three hours) has its renames, its prune and its uploads refused like any
  superseded step's (#3040). A job that waited for its backup directory and
  runs again keeps its attempt, and claims the lock again.

**A stalled backup directory can still hold the lock.** The contents of every
file are written outside the lock, so a hung NFS mount no longer holds the
lock while a step writes its state or its manifest. But the renames into
place, the moves into the trash, and the finish step's
[marker sync](#the-last-good-marker) are file-system calls made inside the
lock's transaction. A mount that stalls between a step's write and its rename
still makes Cancel, new backup requests and the heartbeat's sweep wait behind
it until their database query times out. The start step reads the
directory's `.kiln-dir-id` before it takes the lock; only the very first
start on a directory with no id creates one inside it.

### Start a backup from a release console

`KilnCMS.Backups.request/2` is how every in-app backup starts: the page's
buttons call it as the signed-in platform admin, and a console calls it as the
backup system actor. `bin/backup run [--components db,media] [--wait]` does
this for you, with exit codes and `--json` ([Backups from the command
line](backup-cli.md)). The raw call, on a running node with `rpc`:

```bash
bin/kiln_cms rpc '{:ok, result} = KilnCMS.Backups.request([trigger: "console"], KilnCMS.Backups.system()); IO.inspect(result)'
# %{status: :started, chain: "5f0c7c1e-…"}
```

The match makes `rpc` fail loudly on a refusal rather than exit 0. The result
is one of:

| Result | Meaning |
|---|---|
| `{:ok, %{status: :started, chain: chain}}` | It is running. |
| `{:ok, %{status: :queued, chain: running}}` | Another backup is running; this one starts after it. `chain` is the running one. |
| `{:ok, %{status: :folded, chain: running}}` | One of the same kind is already queued (a fresh backup, or a resume of the same stamp), and it covers this request. |
| `{:error, {:queue_busy, queued}}` | One of another kind is queued (`queued` is `:backup` or `{:resume, stamp}`). Nothing changed; ask again once it has started ([above](#back-up-while-another-backup-runs)). |
| `{:error, reason}` | `:disabled`, `:no_database_url`, `:no_pg_dump` or `:no_pg_restore`; for a resume, `:invalid_stamp`, `:in_flight`, `:no_such_run`, `{:not_resumable, status}`, `{:canceled_recently, seconds}` (canceled less than 150 seconds ago, [above](#cancel-a-running-backup); `seconds` is what is left) or `:no_state`; for `:components`, `:invalid_components`, `:components_with_resume` or `:no_media_dir` ([below](#back-up-only-the-database-or-only-the-media)); or `:forbidden` for an actor who may not ask. |

The trigger is cut to 64 characters, with credentials redacted, before it is
stored. Other calls:

- **Resume**: `KilnCMS.Backups.request([trigger: "console", resume: "20260805-031700"], KilnCMS.Backups.system())`.
- **Only some components**: `KilnCMS.Backups.request([trigger: "console", components: [:db]], KilnCMS.Backups.system())`
  ([below](#back-up-only-the-database-or-only-the-media)).
- **What is running**: `KilnCMS.Backups.in_flight()` returns `nil`, or the
  chain, its stamp, `resume` (the stamp a resume continues, `nil` for a fresh
  backup), trigger, step, part, `parts_total`, `components` (what the
  running backup covers, as `[:db]`, `[:media]` or `[:db, :media]`; `nil` on a
  node without the backup's directory, and until its start step has run),
  phase (`:running` or `:finishing`), `acquired_at` and the queued request
  (`%{trigger, resume, components, requested_at, folds}`, where `components`
  `nil` means everything, or `nil`).
- **Wait for it**: `KilnCMS.Backups.await(chain)` returns `:ok` once that
  chain's backup succeeded, else `{:error, reason}`: the run's error,
  `:canceled`, `{:skipped, error}`, `:no_run` (the chain ended without a run,
  as a resume refused or [canceled](#cancel-a-resume-that-is-waiting-to-start)
  before it picked its backup up does) or `:timeout`. It polls the
  database (every 2 s, for up to 3 hours by default; `:interval` and
  `:timeout` in ms), so it works from any node. A timeout stops the wait, not
  the backup.

**Deprecated.** `KilnCMS.Backups.enqueue/1` is `request/2` as the system actor
and returns the same map (it returned the `Oban.Job` before #2218).
`KilnCMS.Backups.Worker.run/3` no longer runs a backup inline in the console:
it requests one and waits for it, returning `:ok` or `{:error, reason}`, and
`{:error, :queued}` or `{:error, :folded}` without waiting when another backup
is running (`{:error, {:queue_busy, queued}}` when one of another kind is
queued). For an off-site failure the reason is the run's error text. Both,
the `backups` queue and `KilnCMS.Backups.Worker` are still in this release and will be
removed in a later release, which its changelog will name. Drain the `backups`
queue before upgrading to it.

### Back up only the database or only the media

A backup can cover just the database or just the media: a database dump before
a risky migration, say, without archiving a large media library again. From a
shell only: `bin/backup run --components db` does it with exit codes and
`--json` ([Backups from the command line](backup-cli.md#start-a-backup-and-wait-for-it)),
and the release console call below is what it runs. An
[in-app schedule](#schedule-backups-in-the-app) can also cover one component.
**Back up now** on the Backups page always backs up
everything the deployment has (**Resume** continues a run with the components
it had). You need a running node and the backup
system actor (or a platform admin as the actor).

1. Ask for the components on a running node:

   ```bash
   bin/kiln_cms rpc '{:ok, result} = KilnCMS.Backups.request([trigger: "console", components: [:db]], KilnCMS.Backups.system()); IO.inspect(result)'
   # %{status: :started, chain: "5f0c7c1e-…"}
   ```

   `components:` takes `[:db]`, `[:media]` or `[:db, :media]` (the names as
   strings work too). Leaving it out, or `nil`, backs up everything, as before.
2. Open **Backups** (`/editor/backups`). The in-flight strip shows the backup
   as usual. Its log in **History** starts with "Backup started (console)"
   and then "Backing up only: db" (the line is there only when the backup
   leaves something out), and the row shows only the **Database** badge.
3. When it has finished, the **Database** line of the status panel says
   "Backed up less than a minute ago"; the **Media** line still reports the
   last backup that covered the media
   ([Check the last backup of each component](#check-the-last-backup-of-each-component)).

What a partial backup does differently:

- `dump` is skipped when the backup leaves out the database, and `plan`,
  `archive` and `checksum` when it leaves out the media; the rest of the chain
  (prune, off-site copy, finish) runs as usual.
- The run records its components (`Backups.Run.components`), and the manifest
  records them as `"components"`. Retention and the
  [last-good marker](#the-last-good-marker) treat the database and the media
  of each backup separately already, so a database-only backup never stands in
  for the media.
- **Resume** continues a run with the components it had: a resumed
  database-only run backs up only the database. A resume of a media-only run
  whose start step lands on a node without a media directory is refused there
  (server log: "Backup resume refused: :no_media_dir"), and its History row
  reads "Resume refused: it backs up only media, and the server that picked it
  up has no media directory".
- A request queued behind a running backup keeps its components, and a fresh
  request folding into it widens them
  ([What the queued backup covers after a fold](#back-up-while-another-backup-runs)).

What can go wrong:

| Result | Meaning |
|---|---|
| `{:error, :invalid_components}` | `components:` is empty, not a list, names something other than `:db` or `:media`, or names one twice. |
| `{:error, :components_with_resume}` | `components:` together with `resume:`. A resume backs up what its run did; leave `components:` out. |
| `{:error, :no_media_dir}` | `components:` names `:media`, and this deployment has no media directory (S3 media, or no `MEDIA_DIR`). |
| `{:error, {:queue_busy, {:resume, stamp}}}` | A resume is queued behind the running backup. A fresh backup never folds into it; nothing was queued. Ask again once it starts. |
| A `Skipped` row, "Refused: no_media_dir" | The media directory was gone by the time a media-only backup started. The manifest is left alone. |

**During a rolling deploy.** The migration adds the columns before any node
runs this release, and an older node never reads them, so mixing releases is
safe, but a partial request can turn into a full one:

- a start job that a node from an older release picks up ignores
  `components` and backs up everything;
- a request that an older node queued, or folded into the queued one, covers
  everything, whatever was asked before; this release detects such a request
  by the scope fields that older nodes don't write;
- a resume an older node queued covers everything, so any fresh request folds
  into it.

Nothing is backed up less than asked for. Once every node runs this release,
partial requests are kept as asked.

### Schedule backups in the app

An in-app schedule takes backups from inside the application, as an
alternative to the host's cron job (part of #2219). It runs the same backup as
**Back up now**, through the same lock and queue, and writes the same files.
Schedules are managed on the **Schedule** tab of the Backups page
(`/editor/backups/schedules`), or from a release console when you script it
([Manage schedules from a release console](#manage-schedules-from-a-release-console)).
Only a platform admin may manage them, as on the Backups page: a schedule
backs up every site on the deployment, so a site admin who opens the tab is
turned away.

**Before you start:** a running release with the `add_backup_schedules`
migration applied, in-app backups working on at least one node (**Back up
now** succeeds), the scheduler job on (`KILN_BACKUP_SCHEDULER_CRON` not set to
`false`; [The scheduler job](#the-scheduler-job)), and a platform admin
account.

1. Open **Backups** (`/editor/backups`) and click the **Schedule** tab. The
   page is headed **Backup schedule**. With no schedules yet, the
   **Schedules** list reads "No schedules yet. Backups run when you click
   Back up now, or from the host's cron job." Any reason a schedule couldn't
   run here is a warning above the list
   ([What the Schedule tab shows](#what-the-schedule-tab-shows)).
2. Click **Add a schedule**. The **Add a schedule** form opens, filled in
   with a daily backup at 03:00 of everything this deployment backs up,
   starting today, in the deployment's default time zone (`Etc/UTC` unless
   `config :kiln_cms, KilnCMS.Events, time_zone: …` sets another), enabled.
3. Fill it in:

   | Field | What it takes |
   |---|---|
   | **What to back up** | **Database**, **Media**, or both. **Media** is grayed out, with "Media isn't archived on this deployment, so a schedule can't include it.", when the media are in S3 or there is no `MEDIA_DIR`. |
   | **How often** | **Every 2 hours**, **Every 4 hours**, **Every 8 hours**, **Every 12 hours**, **Every day**, **Every week**, **Every 2 weeks** or **Every month**. The four sub-daily ones need **Keep for (days)** ([Back up more often than daily](#back-up-more-often-than-daily)). |
   | **At** | The local time, `HH:MM`, in the schedule's time zone. For a sub-daily schedule, the first backup of the day; the hint under the box says "One backup at this time, and the others every 8 hours around the clock." |
   | **Starting on** | The first local date it may fire. Every week and every 2 weeks take their weekday from it (every 2 weeks also its week), every month its day of the month (the 31st becomes the month's last day). |
   | **Time zone** | An IANA name such as `Europe/Paris`. The box suggests about thirty common zones as you type, and takes any zone the time zone database knows. |
   | **Enabled** | Ticked, it runs; unticked, it is saved paused. |
   | **Keep the newest** | Optional, 1 to 1000: how many of this schedule's newest backups of each component to keep however old. Empty for none. |
   | **Keep for (days)** | 1 to 3650: how long this schedule's own backups are kept. Optional for daily and longer, where empty keeps them for `BACKUP_KEEP_DAYS` (the hint under the box gives this deployment's value). Required for a sub-daily schedule. |

   The two keep fields are under **How long to keep its backups**, and are
   explained in
   [Set how long a schedule keeps its backups](#set-how-long-a-schedule-keeps-its-backups).
   Under them, **Dead-man's switch ping URL** takes an optional check URL
   that the schedule's backups ping
   ([Ping an outside check after each scheduled backup](#ping-an-outside-check-after-each-scheduled-backup)).

   As you change it, a preview under the fields shows the cadence in words
   ("Every week on Tuesday at 04:15 (Europe/Paris)") and when it would first
   back up: "Next backup: in 3 days (2026-11-17 04:15)", in the schedule's
   own zone. When it wouldn't run, the preview says why instead: "It won't
   run while it's paused." with **Enabled** unticked, or "It won't run on
   this deployment until the warning above is resolved." when the scheduler
   is off or backups can't run here. A time zone the database doesn't know
   shows no preview, and "is not a known time zone" under the box. The
   preview also estimates what the schedule keeps: "Keeps about 15 backups at
   a time of each of: Database." for a daily schedule with the keep fields
   empty and the default 14 days.
4. Click **Save schedule**. The page flashes "Schedule saved.", the form
   closes, and the schedule is a card in the **Schedules** list: its cadence,
   what it backs up ("Database", "Database + Media"), "Next run: in 16 hours"
   and "No scheduled run yet". The create is recorded in the instance
   security log as **Backup schedule created**
   ([security-events.md](security-events.md#the-instance-log)).
5. After its window has passed, the card reads "Last window: started" and
   "Last scheduled run: Succeeded (2026-11-13 02:00 UTC)". Click that line:
   **Backups** opens on the **History** page that holds the run
   (`/editor/backups?run=<id>`), scrolled to its row, which is highlighted
   and whose trigger reads **Scheduled**.

The **Backups** tab then shows "Next scheduled backup: in 16 hours" under its
heading, linking back to the Schedule tab.

**Change, pause or delete a schedule** from its card:

- **Edit** opens the **Edit schedule** form with the stored values. Change
  them and click **Save schedule**, or **Cancel**. One form is open at a
  time: while one is, **Add a schedule** and every **Edit** are hidden.
  Changing the interval, time, start date, time zone or components means no
  window from before the edit fires
  ([When a schedule fires](#when-a-schedule-fires)).
- **Pause** flashes "Schedule paused.": the card reads "Paused" and shows no
  next run. **Resume** flashes "Schedule resumed." and, like an edit, fires
  no window it missed while paused.
- **Delete** asks first, "Delete this schedule? Backups it already took stay,
  and age out after 14 days (BACKUP_KEEP_DAYS), never sooner.", then
  flashes "Schedule deleted." For a schedule with a keep value set, the
  question starts "Delete this schedule? Its keep settings stop applying."

Each change that alters a value is recorded as **Backup schedule changed**,
and a delete as **Backup schedule deleted**. The line under the list reads
"Backups are kept for BACKUP_KEEP_DAYS (14 days) unless a schedule keeps its
own longer or shorter; the newest finished backup of each component is always
kept."

**When someone else changes the schedule you are editing.** The values the
form edits (what to back up, how often, the time, start date, time zone,
**Enabled** and the two keep fields) are noted when you click **Edit**. If
another admin, or a console, changes any of them before you save, nothing is
saved, so a form opened earlier never undoes their change (a pause, say):

1. The page flashes "This schedule changed since you opened it, so it wasn't
   saved. The form now holds the stored values, with what you entered beside
   them: re-enter the changes you still want and save."
2. The form stays open, now holding the values as stored. Above it, **Not
   saved: another admin changed this schedule** lists each field with **You
   entered** and **Stored now**, and marks the fields that differ
   "(differs)".
3. Re-enter what you still want and click **Save schedule**; it is compared
   with the stored values you now see. **Cancel** closes the form and the
   comparison.

A schedule deleted meanwhile, or changed to one the form can't offer, closes
the form instead. The scheduler's own writes on the schedule, such as
claiming a window, don't count as a change.

**If your platform admin role ends while the tab is open** (you were demoted,
or a time-limited grant expired), the page goes to the access-denied page by
itself, without waiting for a click. Nothing more is read or changed first, and
a schedule you were editing is not saved. See
[What happens to an open page when a temporary role ends](account-administration.md#what-happens-to-an-open-page-when-a-temporary-role-ends).

**What can go wrong:**

| Message | Meaning |
|---|---|
| "is not a known time zone" under **Time zone** | The zone isn't in the time zone database. Use an IANA name (`Europe/Paris`, `America/New_York`), not an abbreviation (`CET`). |
| "must have 1 or more items" under **What to back up** | Every box is unticked. Tick **Database**, **Media** or both. |
| "This schedule changed since you opened it, so it wasn't saved. …" | Someone changed the schedule since you clicked **Edit** (above). Nothing you entered was saved; it is shown beside the stored values. |
| "must be at least as long as the schedule's interval, unless a number of backups to keep is set" under **Keep for (days)** | **Keep for (days)** is shorter than one interval (1 day for daily, 7 weekly, 14 every 2 weeks, 31 monthly) and **Keep the newest** is empty. The schedule would keep nothing of its own but the newest backup. Raise the days or set **Keep the newest**. |
| "is required for a schedule that runs more often than daily" under **Keep for (days)** | **How often** is every 2, 4, 8 or 12 hours and **Keep for (days)** is empty ([Back up more often than daily](#back-up-more-often-than-daily)). |
| "That schedule no longer exists." | It was deleted in another tab or by another admin. |
| "This schedule can't be edited here: it can only be paused, resumed or deleted." | The schedule holds a value the form can't offer ([A schedule the tab can only pause, resume or delete](#a-schedule-the-tab-can-only-pause-resume-or-delete)). |
| "Only a platform admin can change backup schedules." | The schedule's policy refused the write: the account is not a platform admin. |
| "Couldn't change the backup schedule." | The write failed for another reason, usually the database; try again. |

### A schedule the tab can only pause, resume or delete

The form offers what this release and this deployment can run: every
interval from every 2 hours to monthly, the database, and the media when
there is a media directory. A
schedule that stores anything else has no **Edit** button, only **Pause** or
**Resume** and **Delete**, and its card says why:

- "A newer release saved this schedule with a value this release doesn't
  know, …": an interval or component written by a newer release, seen after
  rolling back. Its cadence reads "An interval this release doesn't know
  (`<value>`)" when the interval is the unknown value.
- "This schedule backs up media, which isn't archived on this deployment,
  …": the media directory was removed after the schedule was made.

Editing one would mean changing a value the form can't show, so the tab
doesn't. Pause it, or delete it and add a new one.

### Manage schedules from a release console

For scripts and automation, the same code interfaces the tab uses work from a
release console. The actor must be an account whose effective platform role
is admin.

1. Create the schedule on a running node with `rpc`. This one backs up the
   database every day at 03:00 Paris time, starting today:

   ```bash
   bin/kiln_cms rpc '
   admin = KilnCMS.Accounts.get_user_by_email!("you@example.com", authorize?: false)

   {:ok, s} =
     KilnCMS.Backups.create_backup_schedule(
       %{components: [:db], interval: :daily, time_of_day: ~T[03:00:00],
         starts_on: Date.utc_today(), time_zone: "Europe/Paris"},
       actor: admin
     )

   IO.inspect(Map.take(s, [:id, :interval, :time_of_day, :time_zone, :starts_on, :enabled, :baseline_at]))'
   # %{baseline_at: ~U[2026-11-12 10:41:07.512903Z], enabled: true, id: "0c4e…",
   #   interval: :daily, starts_on: ~D[2026-11-12], time_of_day: ~T[03:00:00],
   #   time_zone: "Europe/Paris"}
   ```

   The match makes `rpc` fail loudly on a refusal rather than exit 0. The
   fields are:

   | Field | Values | Default |
   |---|---|---|
   | `components` | `[:db]`, `[:media]` or `[:db, :media]` (de-duplicated and put in that order) | required |
   | `interval` | `:every_2h`, `:every_4h`, `:every_8h`, `:every_12h`, `:daily`, `:weekly`, `:fortnightly` or `:monthly` | required |
   | `time_of_day` | local wall time in `time_zone`, cut to the minute | required |
   | `starts_on` | a local date in `time_zone`; nothing fires before it. Weekly and fortnightly take their weekday from it, fortnightly also its week parity, monthly its day of the month (the 31st becomes the month's last day) | required |
   | `time_zone` | an IANA zone such as `"Europe/Paris"` | `"Etc/UTC"` |
   | `enabled` | `true` or `false` | `true` |
   | `keep_count` | 1 to 1000: keep this schedule's newest N backups of each component, however old ([below](#set-how-long-a-schedule-keeps-its-backups)) | `nil` (none) |
   | `keep_days` | 1 to 3650: how long this schedule's own backups are kept; at least one interval long unless `keep_count` is set; required for the four sub-daily intervals ([below](#back-up-more-often-than-daily)) | `nil` (`BACKUP_KEEP_DAYS`) |
   | `ping_url` | a check URL the schedule's backups ping, checked as a webhook URL is; `nil` clears it ([below](#ping-an-outside-check-after-each-scheduled-backup)) | `nil` (none) |

2. Open the **Schedule** tab (`/editor/backups/schedules`): the schedule is
   a card there, as in the steps above.

**Other calls**, each with `actor: admin` as above:

- **List them:** `KilnCMS.Backups.list_backup_schedules(actor: admin)`.
- **Fetch one:** `KilnCMS.Backups.get_backup_schedule(id, actor: admin)`
  (`{:ok, nil}` when there is none).
- **Change one:** `KilnCMS.Backups.update_backup_schedule(s, %{time_of_day: ~T[02:00:00]}, actor: admin)`.
  It accepts the same nine fields; anything else is refused. `nil` clears a
  keep field or the ping URL, and changing only the keep fields or the ping
  URL never rebaselines the schedule. A console change
  to a schedule someone has open in the tab makes their save refused, as
  above.
- **Pause and resume:** `update_backup_schedule(s, %{enabled: false}, actor: admin)`,
  then `%{enabled: true}`.
- **Delete one:** `KilnCMS.Backups.destroy_backup_schedule(s, actor: admin)`
  returns `:ok`.

The security log records console changes as it records the tab's. A change
that resubmits the same values records nothing.

**What can go wrong:**

| Error | Meaning |
|---|---|
| `time_zone`: "is not a known time zone" | The zone isn't in the time zone database. Use an IANA name (`"Europe/Paris"`, `"America/New_York"`), not an abbreviation (`"CET"`). |
| `keep_days`: "is required for a schedule that runs more often than daily" | A sub-daily `interval` with no `keep_days`, on a create, a switch to a sub-daily interval, a change that clears `keep_days`, or any change but `enabled` to a sub-daily schedule that has none ([below](#back-up-more-often-than-daily)). |
| `keep_days`: "must be at least as long as the schedule's interval, unless a number of backups to keep is set" | `keep_days` below 1 (daily), 7 (weekly), 14 (fortnightly) or 31 (monthly) with no `keep_count`. Checked when the interval or either keep field changes. |
| `keep_count`: "must be less than or equal to 1000", `keep_days`: "… 3650", or either "must be greater than or equal to 1" | A keep value out of range. |
| `components`: "media isn't archived on this deployment" | `:media` on a deployment with no media directory (S3 media, or no `MEDIA_DIR`). |
| `Ash.Error.Invalid` on `components` or `interval` | An empty list, a component other than `:db` or `:media`, or an interval that doesn't exist. |
| `Ash.Error.Forbidden` | The actor is not a platform admin (a site admin is not enough), or you passed `KilnCMS.Backups.system()`, which may not manage schedules. |
| `** (Ash.Error.Query.NotFound)` from `get_user_by_email!` | No account has that email address. |

### What the Schedule tab shows

Everything on the tab comes from the same status the alarm uses, so a "Next
run" shown there is one the scheduler will act on. Each schedule's card shows:

- **Its cadence**, such as "Every 8 hours from 03:00 (Europe/Paris)", "Every
  day at 03:00 (Europe/Paris)", "Every week on Thursday at 02:30 (Etc/UTC)", "Every 2 weeks on Thursday at 02:30
  (Etc/UTC), from 2026-01-01" or "Every month on day 15 at 03:00 (Etc/UTC)",
  and what it backs up ("Database", "Database + Media").
- **"Next run: in 16 hours"** (or "due now") only when the schedule can fire
  here: it is enabled, the scheduler is on, this node can run backups, and it
  covers a component this deployment has. Otherwise there is no next run.
- **"Paused"** for a disabled schedule.
- **The last window's outcome:** "Last window: started", "Last window: queued
  behind another backup", "Last window: joined a queued backup", "Waiting:
  another kind of backup is queued; this one starts once the queue clears.",
  "Waiting: the server that checked can't run backups (`<reason>`); another
  server can take it." (`no_pg_dump`, `no_pg_restore` or `no_database_url` on
  the node that ticked), or "Last window refused: `<reason>`" (`disabled` or
  `no_media_dir`). This says what the window asked for, not how the backup
  went.
- **The last scheduled run:** "Last scheduled run: Failed (2026-11-13 02:00
  UTC)", the newest backup run that this schedule took part in and how it
  ended (Succeeded, Failed, Running, Skipped or Canceled), linking to that
  run's row in **History** (`/editor/backups?run=<id>`, on whichever page
  holds it); or "No scheduled run yet". A link to a run that is gone, or
  that isn't a run id, opens the first History page with "That backup isn't
  in the history."
- **What it keeps:** "Keeps its newest 7 backups, and every one from the last
  30 days" with **Keep the newest** set, otherwise "Keeps its backups for 30
  days", or "Keeps its backups for 14 days (BACKUP_KEEP_DAYS)" with neither
  set.
- **Its ping URL**, only when one is set: "Ping URL:" and the URL masked, then
  how the last ping went
  ([Ping an outside check after each scheduled backup](#ping-an-outside-check-after-each-scheduled-backup)).
- **"This schedule runs more often than daily without Keep for (days), …"**
  on a sub-daily schedule stored without keep days
  ([Back up more often than daily](#back-up-more-often-than-daily)).
- **"The scheduler (KILN_BACKUP_SCHEDULER_CRON) can go 6 hours between runs,
  longer than this schedule's interval, …"** when the scheduler can go
  longer between ticks than the schedule's interval, so some of its windows
  are skipped ([The scheduler job](#the-scheduler-job)). The form's preview
  says the same while you pick the interval.

Above the list, a warning box appears when any of these holds:

| Warning | When |
|---|---|
| "The scheduler is turned off on this deployment (KILN_BACKUP_SCHEDULER_CRON), so these schedules don't run." | `KILN_BACKUP_SCHEDULER_CRON` is `false` ([The scheduler job](#the-scheduler-job)). |
| "KILN_BACKUP_SCHEDULER_CRON isn't a valid cron expression, so the scheduler is off and these schedules don't run." | `KILN_BACKUP_SCHEDULER_CRON` doesn't parse, such as `0 0 31 2 *` (31 February), which Oban refuses ([The scheduler job](#the-scheduler-job)). |
| "KILN_BACKUP_SCHEDULER_CRON only matches a date that doesn't exist, such as 31 February, so these schedules never run." | `KILN_BACKUP_SCHEDULER_CRON` parses but names no real date, on an Oban release that accepts such an expression ([The scheduler job](#the-scheduler-job)). |
| "In-app backups can't run here, so schedules are skipped: `<reason>`" | This node can't run backups: `BACKUP_ENABLED=false`, no database connection, or no PostgreSQL client tools. |
| "The scheduler hasn't run since 2026-11-13 09:12 UTC. Check that background jobs are running." (or "… hasn't run yet.") | The scheduler is on, and no scheduler job has started since the newest run of `KILN_BACKUP_SCHEDULER_CRON` (read in UTC) that is at least five minutes old, although an enabled schedule was created, edited or resumed before that run. Each run gets five minutes to start: at the default `* * * * *` that is five minutes of silence, at `0 * * * *` a tick missed at 09:00 shows from 09:05. A weekday-only cron such as `* * * * 1-5` expects nothing after Friday 23:59 until Monday 00:00, so a weekend shows no warning. With `@reboot`, the threshold is five minutes. It reads Oban's `oban_jobs` table, so a job queue that has stopped shows here. |
| "Couldn't check when the scheduler last ran." | Reading `oban_jobs` for that check failed. |
| "Media isn't archived on this deployment, so a schedule can't include it." | A schedule names media and this deployment has no media directory. |
| "On 2026-11-16 03:30 UTC, a backup a schedule or an editor operation keeps was deleted outside the app: Database backup of 2026-07-01 03:17 UTC." and "This usually means the host's scripts/backup.sh is older than this release and ignores .hold markers. …" | In the last eight days, a marker sync found a backup a schedule or an editor operation keeps deleted by something other than the app, usually the host's cron with an older `backup.sh` ([When a backup a schedule keeps is deleted outside the app](#when-a-backup-a-schedule-keeps-is-deleted-outside-the-app)). |

In the list, "Couldn't load the backup schedules." means the schedules
couldn't be read (the alarm thresholds are then the environment's), and
"Couldn't load the last runs." appears once, instead of every card claiming
there was no run, when the runs couldn't be read. While the tab is open it
reads all of this again every minute, and leaves an open form as it is.

The list and the warnings come with this server's backup status, which
reads `manifest.json` from `BACKUP_DIR`. As on the Backups tab
([What History reads from disk](#what-history-reads-from-disk)), that read
runs off the page, one at a time, so a backup directory that hangs can't
freeze the tab or its forms. Until it answers, the list says "Reading the
schedules…". If it doesn't answer within 5 seconds, the list says
"Couldn't check this server's backup status in time, so the schedules
can't be shown. Reload the page to try again.", or, when the tab already
showed them, that the list may be out of date. If the stuck read answers
later, the list fills in.

**On the Backups tab**, the schedules show as:

- "Next scheduled backup: in 16 hours" under the heading, the soonest window
  of any schedule that can run here, linking to the Schedule tab;
- the **Alarm thresholds** section, one line per component with its
  threshold and where it came from: "Alarm after 36 hours without a good
  backup (BACKUP_STALE_AFTER_HOURS)", "Alarm after 252 hours without a good
  backup (its schedule)", or "Alarm after 36 hours without a good backup
  (BACKUP_STALE_AFTER_HOURS; host cron backs it up too)"
  ([below](#how-a-schedule-sets-the-alarm-threshold)). When schedules exist,
  it warns "In-app schedules are turned off (KILN_BACKUP_SCHEDULER_CRON)."
  (`false`), "In-app schedules don't run: KILN_BACKUP_SCHEDULER_CRON isn't a
  valid cron expression.", "In-app schedules never run:
  KILN_BACKUP_SCHEDULER_CRON only matches a date that doesn't exist, such as
  31 February." ([The scheduler job](#the-scheduler-job)), or "Scheduled
  backups can't run here: `<reason>`".

**On the Overview page**, once an enabled schedule exists, the platform
admins' backup strips (the neutral "Backups aren't set up yet" one and the red
one) gain an **Open the schedule** link beside **Open Backups**, and say:

- "First scheduled backup: in 3 hours. You can take one now from Backups."
  (neutral strip) or "Next scheduled backup: in 3 hours. You can also take
  one now from Backups." (red strip), when every component the strip is about
  (never backed up, failed, or stale) has an enabled schedule that can run
  here; the time is the soonest of theirs;
- otherwise, that scheduled backups run "from the in-app schedules on the
  Schedule tab of Backups or from" the host's cron job: a schedule that covers
  only some of those components, or can't run here, is no promise for the
  rest.

Without an enabled schedule, the strips say scheduled backups are the host's
cron job, as before.

The red strip says any of these lines only when some component was never
backed up, failed, or is stale. When its only lines are about retention
([When retention is skipped or stops](#when-retention-is-skipped-or-stops))
or the off-site copy
([When a backup reaches only some destinations](#when-a-backup-reaches-only-some-destinations)),
the backups are running on time, so it keeps just its links (#3005).

### When a schedule fires

`KilnCMS.Backups.Scheduler` runs every minute on the `scheduling` queue
(`KILN_BACKUP_SCHEDULER_CRON`). Each tick reads the enabled schedules and asks
for a backup for every schedule whose **window** (one occurrence, such as
"03:00 Paris on 12 November") has come and not yet been claimed. The claim is
written in the same transaction that starts, queues or folds the backup, so a
window fires once however many nodes tick.

- **Schedules due together make one backup.** Two schedules due in the same
  minute (a database one and a media one, say) are one backup covering both,
  not one queued behind the other.
- **It goes through the queue like Back up now.** While a backup runs, the
  scheduled one queues behind it ("Last window: queued behind another
  backup"), or folds into a queued fresh backup ("Last window: joined a queued
  backup"). It never folds into a queued **Resume** (#2540): the window stays
  due, is asked for again every minute, and starts once the queue clears. The
  wait is logged once per window, "Scheduled backup `<id>` waits: a resume of
  `<stamp>` is queued; …".
- **Only the latest window fires.** A window that passed while nothing ran the
  scheduler (the app was down, or the job was off) is not made up later: when
  the scheduler runs again, the latest window fires within a minute, and
  earlier skipped ones are logged once, "Scheduled backup `<id>` missed earlier
  windows (nothing ran the scheduler): only the latest one runs".
- **No retry within a window.** A window is claimed when its backup is asked
  for. If that backup then fails (after its steps' own retries), the schedule
  waits for its next window; take one with **Back up now** or **Resume** in
  the meantime. Only a window whose backup was never asked for (a queued
  Resume, a node without the client tools, below) is asked for again each
  minute. Why it is this way, and why the claim shares the backup lock's
  transaction: [ADR 0044](decisions/0044-a-schedule-sets-the-alarm-threshold-only-while-it-can-run-and-a-claimed-window-is-never-retried.md).
- **Editing rebaselines it.** Changing the interval, time, time zone, start
  date or components, or resuming a paused schedule, means no window from
  before the change fires: moving a 03:00 schedule to 02:00 at 02:30 doesn't
  fire 02:00 at once, and resuming a schedule paused for a week doesn't fire
  the window it missed. Pausing changes nothing else.
- **Time zones and daylight saving.** A time that doesn't exist on a
  spring-forward night moves forward past the gap (02:30 fires at 03:00 local),
  and a time that occurs twice on a fall-back night fires at its first
  occurrence. It fires once either way.
- **Media on a node without a media directory.** The node that ticks decides.
  A database and media schedule there backs up the database only, with the
  warning "Scheduled backup `<id>` covers the media, but this node has no
  media directory configured (MEDIA_DIR): only the database is backed up". A
  media-only schedule there has nothing to back up: its window is refused
  ("Last window refused: no_media_dir").
- **`BACKUP_ENABLED=false` refuses each window.** The window is claimed as
  refused ("Last window refused: disabled", logged once), so nothing asks
  again until the next window.
- **A node that can't run backups defers the window.** With no `pg_dump`, no
  `pg_restore` or no database URL on the node that ticked, the window stays
  due and is asked for again every minute, so a node that can run backups
  takes it. The wait is logged once per window, "Scheduled backup `<id>` waits:
  :no_pg_dump on this node; …".
- **Host cron and a schedule on one component take two backups.** The
  scheduler does not know about cron. Turn one of them off, or schedule them
  apart (cron does not take the backup lock).
- **Retention follows the schedule's keep settings.** Every scheduled backup
  is a full set of its components. Without keep settings it is pruned by
  `BACKUP_KEEP_DAYS` like any other; with them, as in
  [Set how long a schedule keeps its backups](#set-how-long-a-schedule-keeps-its-backups).
- **A Back up now that joins a scheduled backup makes it not the schedule's
  own.** When a manual or console request folds into a queued scheduled one
  (or the other way round), the run takes the manual or console trigger. Its
  backups never count toward the schedule's keep count, and are kept for
  `BACKUP_KEEP_DAYS` or the schedule's **Keep for (days)**, whichever is
  longer.

### Set how long a schedule keeps its backups

A schedule can keep its own backups longer or shorter than `BACKUP_KEEP_DAYS`,
and can keep its newest N backups however old, so a weekly schedule keeps a
few weeks of history and a component no one backs up for a while still has
its last few sets (part of #2219). You need a platform admin account and a
schedule, or the steps to add one
([Schedule backups in the app](#schedule-backups-in-the-app)).

**Before you start**, if host cron prunes this backup directory
(`backup.sh all` or `backup.sh prune`), replace the host's copy of
`scripts/backup.sh` with this release's on every such host. The app tells
cron what a schedule keeps through [hold markers](#the-hold-markers), and an
older copy ignores them: it deletes a backup the schedule keeps once the
backup is older than `BACKUP_KEEP_DAYS`. During a rolling deploy, wait until
every node runs this release: an older node's prune knows nothing of keep
settings.

1. Open **Backups** (`/editor/backups`), click the **Schedule** tab, and click
   **Edit** on the schedule's card (or **Add a schedule**).
2. Under **How long to keep its backups** ("Both are optional. The newest
   backups are kept however old; the days apply to this schedule's own
   backups. Whichever keeps more wins."), fill in either field or both:
   - **Keep the newest**: a number of backups of each component, 1 to 1000.
   - **Keep for (days)**: 1 to 3650. The hint says what an empty box means
     on this deployment: "Empty keeps them for BACKUP_KEEP_DAYS, 14 days on
     this deployment."

   Under the fields, a standing note reads "If host cron prunes this backup
   directory, its scripts/backup.sh must be from this release: an older
   copy deletes the backups these settings keep.", with an **About the hold
   markers** link. It is always there, adding a schedule or editing one,
   whatever the preview below says: the app can't tell which copy cron
   runs.
3. Read the preview under the fields. It estimates what the schedule keeps,
   "Keeps about 31 backups at a time of each of: Database." for a daily
   schedule keeping 30 days, and warns when:
   - **Keep for (days)** is shorter than `BACKUP_KEEP_DAYS`: "This schedule's
     own backups age out after 5 days, sooner than BACKUP_KEEP_DAYS (14).
     Backups made by hand or by the host's cron still keep BACKUP_KEEP_DAYS."
   - the schedule keeps backups past `BACKUP_KEEP_DAYS` (a longer **Keep for
     (days)**, or a **Keep the newest** reaching further back than that) and
     host cron backed one of its components up here in the last eight days:
     "Host cron also backs up Database here, and this schedule keeps backups
     past BACKUP_KEEP_DAYS. Replace the host's scripts/backup.sh with this
     release's copy first: an older copy deletes them after
     BACKUP_KEEP_DAYS." If you haven't replaced it yet, do it before you
     save.
4. Click **Save schedule**. The page flashes "Schedule saved." and the card
   reads, for example, "Keeps its newest 7 backups, and every one from the
   last 30 days". The security log records **Backup schedule changed** with
   `changed` naming the keep fields
   ([security-events.md](security-events.md#the-instance-log)). Changing only
   the keep fields doesn't move the schedule's next run.
5. The save queues a marker sync, which writes a `kiln-<stamp>.hold` marker
   beside each backup the schedule holds (with
   `KILN_BACKUP_MARKER_SYNC_CRON=false`, the next in-app backup does). List
   `db/` or `media/` on the host to see them, or ask the app what the next
   prune would do; `holds` lists the held stamps of each component:

   ```bash
   bin/kiln_cms rpc '
   {:ok, %{plan: plan}} = KilnCMS.Backups.Retention.run(KilnCMS.Backups.dir(), dry_run: true)
   IO.inspect(plan.holds)'
   # %{db: ["20261012-030000", "20261013-030000", …, "20261113-030000"], media: []}
   ```

   A unit a keep count holds reads `reason: {:keep_count, ["<schedule id>"]}`
   in `plan.keep` ([Keep a backup as a recovery point](#keep-a-backup-as-a-recovery-point)
   has the plan's shape).

The same from a release console, with the admin and schedule fetched as in
[Manage schedules from a release console](#manage-schedules-from-a-release-console):

```elixir
{:ok, s} = KilnCMS.Backups.update_backup_schedule(s, %{keep_count: 7, keep_days: 30}, actor: admin)
# s.keep_count == 7, s.keep_days == 30; %{keep_count: nil, keep_days: nil} clears both
```

**How the two settings decide**, per component the schedule backs up:

- **Keep the newest N** keeps the schedule's own newest N backups, and the
  newest N of its own and host cron's together, however old. Only good
  backups count: complete on disk, from a `Succeeded` run that verified them
  (or imported from cron), not in flight, and not a recovery point or
  [held before an editor operation](#backups-held-before-an-editor-operation). A failed
  backup doesn't use up a place, and a backup taken with **Back up now** or
  from a console never counts.
- **Keep for (days)** is how long the schedule's own backups are kept. It may
  be shorter than `BACKUP_KEEP_DAYS`: then only this schedule's own backups
  age out sooner; manual and cron backups of the same component keep at
  least `BACKUP_KEEP_DAYS`. It may be longer: then cron's backups of that
  component, and backups with no History row, are kept that long too, so a
  backup no schedule made never ages out sooner than one it did. With **Keep
  the newest** empty, it must be at least one interval long (1 day for
  daily, 7 weekly, 14 every 2 weeks, 31 monthly).
- **Both set**: whichever keeps a backup longer. **Neither**: `BACKUP_KEEP_DAYS`,
  as before.
- The newest verified and newest complete backup of each component are kept
  whatever the schedule says (rules 1 to 4 of
  [What retention deletes and what it keeps](#what-retention-deletes-and-what-it-keeps)).
- **A paused schedule still keeps.** Its settings apply to the backups it
  already took.
- **Several schedules on one component** each keep what they keep; a backup
  stays while any of them holds it.
- **Deleting a schedule**, or taking a component out of it, ends its keep
  settings for those backups. They then count like cron's: kept for the
  component's floor (at least `BACKUP_KEEP_DAYS`) and counted toward other
  schedules' **Keep the newest**. Deleting a schedule never shortens how
  long a backup is kept below `BACKUP_KEEP_DAYS`.

**What the estimate means for the disk.** "Keeps about N backups at a time"
is the larger of the backups younger than **Keep for (days)** (one per
interval, counted in hours, plus one) and **Keep the newest** plus one, and
never under two.
The plus one is the backup being made: the prune runs while it is still in
flight, so it keeps N finished backups beside it, and N + 1 sets are on disk
until the next prune. Budget for that with large media archives.

**When the preview warns about the disk** (#2984). The preview warns, without
stopping the save, when a schedule keeps more than 500 backups of each
component: "This schedule keeps about 721 backups of each component. Check
that the backup directory has room for them, or keep fewer." for every 2
hours kept 60 days. It also warns when the estimate times the newest backup
of each component the schedule covers is more than the room in the backup
directory, its free space plus the backups already in `db/` and `media/`:
"This schedule keeps about 15 backups of each component (about 15.0 GB),
more than the backup directory has room for: 10.0 GB free and 0 KB in the
backups already there." The backups already there count as room because
retention hands their space back as new ones are made, so a schedule that
already holds its sets on a disk with space to spare doesn't warn. Backups
something else keeps (a recovery point, a hold before an editor operation,
another schedule, host cron's) count
as room too, so with those on the disk the warning can stay quiet when the
disk is short. The free space is read with `df` and the backups by listing
`db/` and `media/`, when the tab loads, after a change and on its minute
refresh, in the background, `df` for at most 10 seconds as the free-space
check before a backup reads it ([Disk space](#media-backups-in-parts-2218)).
The size half is left out until each covered component has a backup, when
`df` or a listing can't be read, and when `BACKUP_FREE_SPACE_CHECK=false`.

**What can go wrong:**

| Message | Meaning |
|---|---|
| "must be at least as long as the schedule's interval, unless a number of backups to keep is set" under **Keep for (days)** | Raise the days to one interval or more, or set **Keep the newest**. |
| The host-cron notice in the preview | Replace the host's `scripts/backup.sh` (above). The notice is shown whenever cron backed up a component here in the last eight days; the app can't tell which copy of the script cron runs. |
| "Backup retention skipped: couldn't read the backup schedules (…); nothing was deleted" in the server log and the run's log | The prune couldn't read the schedules, so it deleted nothing ([When retention is skipped or stops](#when-retention-is-skipped-or-stops)). |
| "… a backup a schedule or an editor operation keeps was deleted outside the app: …" on the Backups page and the Schedule tab | The host's `backup.sh` predates the hold marker and deleted a backup this schedule keeps. Replace it ([When a backup a schedule keeps is deleted outside the app](#when-a-backup-a-schedule-keeps-is-deleted-outside-the-app)). |
| Backups past `BACKUP_KEEP_DAYS` disappear from a cron-pruned directory, with no warning | The app can't see the directory or reach it with the marker sync, so it neither writes the holds nor notices what cron deleted ([The hold markers](#the-hold-markers)). |

### Back up more often than daily

A schedule can back up every 2, 4, 8 or 12 hours, for a site whose content
changes through the day (part of #2219). You need a platform admin account
([Schedule backups in the app](#schedule-backups-in-the-app)).

Every run is a full set, a database dump (and a media archive, if the
schedule covers media), and **Keep the newest** is a minimum, not a cap. Kept
by age alone, a schedule keeps about

> runs per day × `BACKUP_KEEP_DAYS`

sets of each component: 12 × 14 = 168 for a two-hourly schedule on the
default 14 days. So a sub-daily schedule must set its own **Keep for
(days)**.

1. On **Backups** → **Schedule**, click **Add a schedule** (or **Edit** on a
   schedule's card).
2. Under **What to back up**, tick **Database** only, unless your media
   change as often. A media archive every few hours is the costly part.
3. In **How often**, choose **Every 2 hours**, **Every 4 hours**, **Every 8
   hours** or **Every 12 hours**. **Keep for (days)** is now marked
   required, its hint reads "Required for a schedule that runs more often
   than daily.", and the hint under **At** reads "One backup at this time,
   and the others every 2 hours around the clock."
4. In **At**, enter the first backup of the day. The others follow every N
   hours, wrapping past midnight: 03:00 every 8 hours backs up at 03:00,
   11:00 and 19:00 local time. On a daylight-saving night two of them can be
   an hour closer together or further apart.
5. In **Keep for (days)**, enter how long to keep this schedule's backups,
   say `2`. The preview reads "Keeps about 25 backups at a time of each of:
   Database." for every 2 hours kept 2 days (2 × 12, plus the one being
   made).
6. Click **Save schedule**. The card reads "Every 2 hours from 03:00
   (Europe/Paris)" and "Keeps its backups for 2 days".

From a release console, the same with `interval: :every_2h` and a
`keep_days` ([Manage schedules from a release console](#manage-schedules-from-a-release-console)):

```elixir
KilnCMS.Backups.create_backup_schedule(
  %{components: [:db], interval: :every_2h, time_of_day: ~T[03:00:00],
    starts_on: Date.utc_today(), time_zone: "Europe/Paris", keep_days: 2},
  actor: admin
)
```

How it behaves:

- **Keep for (days) is required** when the schedule is created, switched to
  a sub-daily interval, or has its keep days cleared, and on any edit of a
  sub-daily schedule that has none. **Pause**, **Resume** and **Delete**
  never need it.
- **A sub-daily schedule stored without keep days** (written past the form,
  from a console) still fires, and its backups are kept for
  `BACKUP_KEEP_DAYS`. Its card reads "This schedule runs more often than
  daily without Keep for (days), so its backups are kept for
  BACKUP_KEEP_DAYS. Set Keep for (days) to edit it; you can still pause,
  resume or delete it." **Edit** opens with **Keep for (days)** empty, so
  saving it means setting one.
- **A backup that outlasts the interval** never overlaps the next. The next
  window queues behind it ("Last window: queued behind another backup"),
  and a window after that joins the queued request ("Last window: joined a
  queued backup"), so at most one backup waits.
- **The alarm gets stricter**: a component a sub-daily schedule covers is
  stale after 8 to 18 hours, not the default 36
  ([below](#how-a-schedule-sets-the-alarm-threshold)).
- **The scheduler job must check at least as often as the interval.** Only
  the latest due window fires, so with `KILN_BACKUP_SCHEDULER_CRON` coarser
  than the interval (say `0 */6 * * *` for a two-hourly schedule) the
  windows in between are skipped and logged as missed
  ([The scheduler job](#the-scheduler-job)). The Schedule tab warns on the
  schedule's card and in the form when that is so. The default, every
  minute, is fine.
- **Rolling back to 1.10** keeps the schedule firing on its keep days, and
  its Schedule tab shows it with "Schedules more often than daily can't be
  edited here yet. You can pause, resume or delete it."

### How a schedule sets the alarm threshold

Without a schedule, a component's last good backup is stale after
`BACKUP_STALE_AFTER_HOURS` (default 36). A schedule replaces that threshold for
the components it covers, but only while it is known to run: this node can
run backups, the scheduler is on, the schedule is enabled, its last window was
not refused, and at least one of its windows has come since it was created or
last rebaselined (and since `starts_on`). Until then the environment's
threshold applies, so a schedule that never fires never silences the alarm.

The threshold is the interval plus half of it, at least six hours, for the
shortest such schedule on that component:

| Interval | Stale after |
|---|---|
| every 2 hours | 8 h |
| every 4 hours | 10 h |
| every 8 hours | 14 h |
| every 12 hours | 18 h |
| daily | 36 h |
| weekly | 252 h |
| fortnightly | 504 h |
| monthly | 1116 h |

A weekly schedule therefore **raises** the threshold from the default 36 h:
weekly backups are not an alarm on day two. When host cron has also backed the
component up in the last eight days (an imported run with trigger `cron`), the
threshold is the lower of the schedule's and `BACKUP_STALE_AFTER_HOURS`, and
the Backups page says "host cron backs it up too". Why a schedule that can't
run never sets the threshold:
[ADR 0044](decisions/0044-a-schedule-sets-the-alarm-threshold-only-while-it-can-run-and-a-claimed-window-is-never-retried.md).

### Restoring the database brings back the schedules

The schedules are rows in the database, so restoring a dump restores them as
they were when it was taken: deleted schedules come back, paused or enabled as
they were then, with the last window they had claimed. On the first tick after
the restore, each enabled schedule whose latest window is newer than that fires
within a minute (one extra backup). To avoid it, pause the schedules before
anything ticks: start the restored release with `KILN_BACKUP_SCHEDULER_CRON=false`,
pause or delete them on the **Schedule** tab (it works with the scheduler
off) or from a console, then unset the variable and restart.

A restored schedule also keeps its
[ping URL](#ping-an-outside-check-after-each-scheduled-backup), so the
restored deployment's scheduled backups ping the original deployment's
check until you change or remove the URL. While the original still runs,
that check hears from both and stops proving either is backing up: give
the restored one a check of its own before its first window.

A staging clone made with the [staging scrub](staging-environments.md#the-scrub)
pauses every schedule (`backup_schedules_disabled` in the scrub's summary), so
a clone never runs production's schedules against its own backup directory.
The scrub also clears every schedule's ping URL and last ping, paused or not,
so a schedule resumed on the clone never pings production's check.

### The scheduler job

`KILN_BACKUP_SCHEDULER_CRON` (default `* * * * *`) is when the scheduler checks
the schedules, not when they fire: a window is the schedule's own time, so a
coarser cadence such as `*/5 * * * *` only makes a backup start up to five
minutes late. A cadence coarser than a schedule's interval skips windows,
since only the latest due one fires
([Back up more often than daily](#back-up-more-often-than-daily)). The
Schedule tab warns about it on the schedule's card and in the form's
preview: "The scheduler (KILN_BACKUP_SCHEDULER_CRON) can go 6 hours between
runs, …" for `0 */6 * * *` and an every-2-hours schedule. The gap is worked
out from the expression's minute, hour and weekday fields: `* * * * 1-5`
waits from Friday 23:59 to Monday 00:00 ("over 48 hours"), so it warns on a
daily schedule, and `0 3 * * 0` waits a week. One that restricts the day of
the month or the month has gaps that depend on the calendar, so it counts
as at least a day: every sub-daily schedule is warned about. The default
`* * * * *` never warns. Every minute leaves about 10 000 completed job rows a week, which
Oban prunes after 7 days. `false` (also `off`, `no`, `0` or blank) turns every
schedule off, and the Backups page says so; an unparseable value does the same
and warns on stderr at boot, and the Schedule tab says it isn't a valid cron
expression. One that names no date that exists, such as `0 0 31 2 *`
(31 February), never runs: Oban refuses it as unparseable, and where an Oban
release accepts it, the Schedule tab says it never matches. It is read in every environment, and
`BACKUP_ENABLED=false` does not remove it
([environment-variables.md](environment-variables.md)).

From a console, `KilnCMS.Backups.Scheduler.tick(DateTime.utc_now())` runs one
tick now and returns `:ok`; what it did is in the log and the telemetry below.

**Telemetry.** Each event has measurements `%{count: n}`, emitted only when
`n` is above zero:

| Event | Metadata | When |
|---|---|---|
| `[:kiln_cms, :backups, :schedule, :fired]` | `status` (`:started`, `:queued` or `:folded`), `schedule_ids`, `chain` | A tick asked for a backup and claimed the windows. |
| `[:kiln_cms, :backups, :schedule, :deferred]` | `schedule_ids` | Due windows were refused for now (a queued Resume, or this node can't run backups). Every tick while they wait; the log line is once per window. |
| `[:kiln_cms, :backups, :schedule, :refused]` | `schedule_ids` | Windows were claimed as refused (`BACKUP_ENABLED=false`, or media-only with no media directory). |
| `[:kiln_cms, :backups, :schedule, :narrowed]` | `schedule_ids` | Database and media schedules backed up the database only (no media directory on this node). |
| `[:kiln_cms, :backups, :schedule, :missed]` | `schedule_ids` | Schedules skipped earlier windows; only the latest fired. |
| `[:kiln_cms, :backups, :schedule, :invalid]` | `schedule_ids` (one) | A schedule's window can't be computed (an interval, zone or component this release doesn't know). Logged at most once an hour per schedule per node. |
| `[:kiln_cms, :backups, :schedule, :unreadable]` | `error` (the error's module) | The tick couldn't read the schedules. Logged at most once every 15 minutes. |
| `[:kiln_cms, :backups, :status, :schedules_unreadable]` | `error` (the error's module) | The status couldn't read the schedules and used `BACKUP_STALE_AFTER_HOURS` for every component. Logged at most once every 15 minutes. |
| `[:kiln_cms, :backups, :import, :failed]` | `stamp`, `attempt`, `retry_at` (a `DateTime`), `error` (the redacted cause) | The History importer couldn't write a stamp's row; it waits out a backoff before the next try. Not a scheduler event, listed here with the other backup events ([When an import keeps failing](#when-an-import-keeps-failing)). |

**Rolling deploys and rolling back.** The `add_backup_schedules` migration
only creates the `backup_schedules` table, so an older release runs against
it unchanged. During a rolling deploy a node from before v1.10.0 that
picks up a scheduler job discards it as an unknown worker; the window stays
due, and the next tick on a newer node fires it. After rolling back, the
older release has no scheduler, so **no schedule fires**: make sure host cron
covers you. The table and its rows stay, and fire again when you roll
forward. (`mix ecto.rollback` of the migration drops the table and the
schedules with it.)

### Media backups in parts (#2218)

A large media library as one archive is one multi-gigabyte file to write,
verify, upload and, after a failure, rebuild from nothing. The app and
`backup.sh` split the **set of files** instead. Each part is an ordinary `tar.gz` holding a disjoint
share of the files, so it can be listed, hashed, copied off-site and restored
on its own. (A byte-split of one gzip stream would give pieces that are none of
those.) The reasoning is in [ADR 0034](decisions/0034-media-backups-are-split-by-file-set-into-independent-archives-not-by-bytes.md).

**Settings** (read by the app and by `backup.sh`, by the same names; both are
optional, see [environment-variables.md](environment-variables.md)):

| Variable | Default | Meaning |
|---|---|---|
| `BACKUP_MEDIA_PART_MB` | `400` | Target ceiling on one part, 16 to 10240. It counts the uncompressed **input** bytes, so the archive on disk is usually smaller. A target, not an exact size: a part closes when the next file would pass it, and a single file bigger than the cap becomes a part of its own. Out of range or not a whole number keeps 400 and warns: a boot warning in the app, a `warning:` line on stderr from `backup.sh`. There is no setting that turns splitting off; 10240 is the largest part. |
| `BACKUP_MEDIA_EXCLUDE` | unset | Comma-separated globs, relative to the media directory, to leave out. `*` and `?` stay within one path segment, `**` crosses segments, and a pattern with no `/` matches a file or directory name at any depth. Example: `tmp/**,cache/**`. A pattern ending in `/` (`cache/`) matches nothing: write `cache` (that name at any depth) or `cache/**`. |

**Names.** A set of two or more parts is `kiln-media-<stamp>.part01.tar.gz`,
`.part02.tar.gz`, and so on: two digits, widening to three past 99. A set that
needs only one part keeps the legacy `kiln-media-<stamp>.tar.gz`. With
[backup encryption](#encrypting-backups) on, each name ends in `.age`.

**What is and is not in the set**

- Regular files and symlinks (stored as symlinks). Sockets and devices are skipped.
- **File names are archived byte-exact, including names that are not valid
  UTF-8.** A name the server's file-name encoding cannot represent or stat is
  left out of the set, never silently: it is counted and shown as a warning in
  the run's log (and in the server log), with up to five examples, so an
  operator can see that files are missing from the backup. (`plan.json` carries
  the two additive keys `unreadable_names` and `unreadable_examples`.)
- **A folder that can be listed but not entered** (mode 0644, say) fails the
  backup, naming the folder: fix its permissions, or leave it out with
  `BACKUP_MEDIA_EXCLUDE`. Before #2477 the app left its files out and counted
  them as names the encoding cannot represent.
- **Empty directories and directory modes, owners and timestamps are not
  preserved.** Restoring recreates directories as it extracts files into them,
  owned by the user running the restore with that user's default mode
  (typically `root:root`, `0755`). Restoring as root? `chown -R` the media root
  to the user the app runs as afterwards.
- The file list is fixed when the backup starts. A file uploaded after that is
  in the next backup, not this one. A file deleted before its part is written is
  dropped, and the Run's log (`backup.sh`: a `warning:` line on stderr) says how
  many.

**Checksums.** Every part has a SHA-256, and so does the set (the SHA-256 of
all the parts' bytes joined in order, what `cat part* | sha256sum` prints). They
are recorded three ways (`backup.sh` records the per-part hashes, in the
manifest and the sidecar; the set's hash is the app's alone):

- in `manifest.json`, one flat entry per part with the additive keys `sha256`,
  `part` and `parts_total` (the manifest `version` stays 1):

  ```json
  {"kind": "media", "path": "media/kiln-media-20260805-031700.part01.tar.gz",
   "bytes": 419430400, "verified": true, "sha256": "3b1f…",
   "part": 1, "parts_total": 2}
  ```

- on the History row (the Run keeps each part's name, size and hash);
- in sidecar files next to the data, in `sha256sum -c` format:
  `media/kiln-media-<stamp>.sha256` (one line per part) and
  `db/kiln-db-<stamp>.sha256`. `backup.sh` writes both too.

```text
3b1f…e9  kiln-media-20260805-031700.part01.tar.gz
8c02…41  kiln-media-20260805-031700.part02.tar.gz
```

An app-made backup is **verified** only when `tar -tzf` passed, the file's size
matches what was hashed, **and** a SHA-256 was recorded. An imported cron
backup stays `unverified (imported)`; its sidecar supplies the hash recorded
on the row, but nothing is re-checked on import.

**Interrupted? Resume it.** A failed, killed or canceled backup leaves its
finished work in `<BACKUP_DIR>/.work/<stamp>/`: the file lists and a
`state.json` recording each finished step and part with its hash. Every in-app
backup has this directory, a database-only one (S3 media adapter, or no media
directory) included. The directory is mode 0700, the files 0600, and it is
removed only when the backup succeeds. A backup that reached none of its
off-site destinations fails, so a run that failed off-site can be resumed
too. A partly off-site backup has succeeded, so it has no work
directory; **Re-send** sends its files from `BACKUP_DIR` instead. A directory older than three days is swept
automatically, and with it the chance to resume.

1. Open **Backups** (`/editor/backups`) as a platform admin and scroll to
   **History**.
2. On the `Failed` (or "Interrupted") or `Canceled` row, click **Resume**. The
   button shows only when the work files are still there. A succeeded, skipped
   or imported row, or a run that is still working, has none.
3. The page shows "Backup resumed — this page updates when it finishes." The
   same row goes back to `Running`, keeping its stamp and start time. If
   another backup is running, the resume
   [queues behind it](#back-up-while-another-backup-runs) instead.

Right after a Cancel, wait about two and a half minutes before clicking
**Resume** ([why](#cancel-a-running-backup)); a click sooner is refused with
how many seconds are left.

**A resume that can't run says so on its row (#2539).** A resume can be
refused after the click, once its start step runs: its files aren't on the
server that picked it up, no server with its backup directory picked it up
([Several nodes and the backup lock](#several-nodes-and-the-backup-lock)), or
its start step crashed before it re-opened the run. The row then shows
"Resume refused: `<reason>`" above the error it already had, and keeps its
status (`Failed` or `Canceled`) and its **Resume** button. A second refusal
replaces the first note rather than adding to it. An interrupted row (still
`Running`, but quiet) is marked `Failed` instead, with the refusal above
"Interrupted: the job was killed or the node stopped". The lock is released,
so a queued backup starts.

What can go wrong when you click **Resume**:

| Message | Meaning |
|---|---|
| "That backup was canceled moments ago. Resume it again in N seconds: a step on a server that lost contact with the database may still be stopping." | It was canceled less than 150 seconds ago. Click again when the time is up. |
| "That backup is running right now." | It is the backup that is running. |
| "A backup is running and a new backup is queued after it, so this resume was not queued. Try again once the queue clears." | A fresh backup waits behind the running one, and a resume never folds into it ([Back up while another backup runs](#back-up-while-another-backup-runs)). Click again once it has started. |
| "A backup is running and a resume of `<stamp>` is queued after it, so this resume was not queued. Try again once the queue clears." | A resume of another backup is already waiting. |
| "That backup can't be resumed: only a failed, interrupted or canceled backup can." | It succeeded, was skipped or imported, or is still working. |
| "That backup can't be resumed: the files it had written are gone." | Its `.work/<stamp>/` is not on this server (swept, deleted, or on another host). |
| "That backup can't be resumed." | Anything else, for example a malformed stamp. |

A resume is also refused, on the row rather than at the click, when backup
encryption is set differently from when the backup started
([When encryption stops a backup](#when-encryption-stops-a-backup)).

A resume reuses a part only if its recorded SHA-256 still matches the file on
disk; anything else is rebuilt. The file list is the one frozen by the first
attempt. A resumed set can therefore mix times (some parts from the first
attempt, some from the resume), and the Run's log says which parts were reused.
Because finished parts are durable, a library too big to finish in one attempt
converges over repeated resumes. From a release console, pass `resume:` to
`KilnCMS.Backups.request/2` ([Start a backup from a release
console](#start-a-backup-from-a-release-console)). A stamp with no failed,
canceled or stale-running run, or whose work files are gone, is refused; a
resume never turns into a fresh backup. Re-running the whole backup remains
the fallback. The reasoning is in [ADR 0037](decisions/0037-a-resume-reuses-a-file-only-on-a-recorded-hash-match-and-the-run-row-decides-whether-it-may-run.md).

> **Operators who copy the backup directory with `rclone sync $BACKUP_DIR`:**
> exclude `.work/**`. It holds lists of media file names (and is removed on
> success), and has no value off-site. Exclude `**/.kiln-trash/**` too: it
> holds files on their way to being deleted
> ([Temporary files and the trash directories](#temporary-files-and-the-trash-directories)).

**Disk space.** A backup needs room for the database dump, plus all finished
media parts, plus one part being written, plus the file lists. Before the
dump, and again before the first media part, the app and `backup.sh` check
the free space where they are about to write (`df -Pk` on `BACKUP_DIR/db` or
`BACKUP_DIR/media`; the app also checks `.work/`, where its lists are)
against an estimate plus 10% plus a 256 MB margin. The dump's estimate is the
size of the newest earlier dump (0 for a first backup); the media's is the
uncompressed input size of the parts still to archive. With
[backup encryption](#encrypting-backups) on, the dump's estimate is doubled
and the media's grows by its largest part, since a file and its encrypted
copy are on disk together for a while. Too little room fails
the run at once, with no retries, naming the free space and what was needed:
free up space, or point `BACKUP_DIR` at a larger disk. If `df` can't be read,
the run warns and goes ahead.

The media estimate is an upper bound. Photos and video are compressed already,
so their parts come out about that size, but TIFF, BMP, SVG, uncompressed
audio and sparse files shrink, and a file linked under two names counts twice.
If a library like that is refused although it fits, or `df` misreports the
disk (some network and FUSE file systems), set `BACKUP_FREE_SPACE_CHECK=false`
for the app and the cron line; a disk that then fills fails the step as
before. In the app, `config :kiln_cms, KilnCMS.Backups,
free_space_margin_bytes:` changes the margin; `backup.sh` always uses 256 MB.

**Retention and off-site.** Retention deletes a media set whole (every part,
then the sidecar), aged by its newest file, so a sweep can never leave half a
set; the dump of the same stamp is aged on its own
([What retention deletes and what it keeps](#what-retention-deletes-and-what-it-keeps)).
Off-site copies the dump, each
part and each sidecar, one copy per file (`rclone copy` for
`BACKUP_RCLONE_REMOTE`), each after its own re-hash. A failed copy, of a data
file or of a sidecar, fails that destination: a part set whose sidecar never
left the host is one `restore.sh` refuses to restore from there. rclone's own
retries come first (`--retries`, 3 by default, settable with `RCLONE_RETRIES`
in the environment of the app or the cron line). In the app, a copy that
still failed retries that destination's off-site step, up to four attempts
1, 5 and 15 minutes apart
([How an in-app backup runs](#how-an-in-app-backup-runs-2218)); a file the
destination already holds unchanged is not sent again. A destination is
marked failed only after its last attempt, and the run fails only when it
reached no destination
([When a backup reaches only some destinations](#when-a-backup-reaches-only-some-destinations)).
Cron copies to `BACKUP_RCLONE_REMOTE` only, does not retry, and fails the run
on the first failed copy.

The app prunes before its off-site copy, so expired backups are removed even
when the off-site copy then fails. Cron prunes only at the end of a run that
succeeded, off-site copy included. Neither touches the backup being taken: the
app's is in flight, and cron's is the newest complete one.

The re-hash costs one extra sequential read of every file per destination,
and only when a destination is set. It is far quicker than the upload that follows, and it leaves
the file in the page cache for rclone's own read.

### Off-site credentials stay out of the rclone command line (#2690)

A command's arguments are not private: `/proc/<pid>/cmdline` is
world-readable, `ps` on the host shows a container's processes, and monitoring
agents record them, for the minutes a copy takes. So when `BACKUP_RCLONE_REMOTE` is a connection
string, the app and `backup.sh` both hand its parameters to rclone as
`RCLONE_CONFIG_<NAME>_<KEY>` environment variables of that one `rclone`
process, and give rclone only the remote's name and path:

| `BACKUP_RCLONE_REMOTE` | rclone's argument | rclone's environment |
|---|---|---|
| `r2:kiln-backups` | `r2:kiln-backups/db` | nothing added |
| `:s3,provider=Cloudflare,access_key_id=…,secret_access_key=…:kiln-backups` | `kiln_offsite:kiln-backups/db` | `RCLONE_CONFIG_KILN_OFFSITE_TYPE=s3`, `…_PROVIDER=Cloudflare`, `…_ACCESS_KEY_ID=…`, `…_SECRET_ACCESS_KEY=…` |
| `r2,secret_access_key=…:kiln-backups` | `r2:kiln-backups/db` | `RCLONE_CONFIG_R2_SECRET_ACCESS_KEY=…` (overrides that key of `r2` in `rclone.conf`) |

A key without a value means `true`; a value in `'…'` or `"…"` may contain `,`
and `:`, and a doubled quote stands for one, as in rclone. Two forms are left
as written, credentials included, so prefer a named remote:

- an overridden named remote whose name is not letters, digits and `_` only
  (`my-r2,secret_access_key=…:bucket`): rclone cannot look such a name up as a
  variable;
- a string neither the app nor rclone can parse; rclone then fails, and its
  error is redacted before it is recorded.

The name `kiln_offsite` is reserved for this: a `[kiln_offsite]` section in
your `rclone.conf` would supply the keys the connection string does not set.

The same holds for what is written down. The run's log, its error and the
off-site destination key go through `KilnCMS.Backups.Redact`, which removes
`key=value` credentials and every value it passed to rclone. `backup.sh` prints
`Off-site copy → kiln_offsite:kiln-backups`, not the string, but still writes
the string as given to `manifest.json`'s `offsite` (redacted when the app
imports it): one more reason to prefer a named remote.

### When an off-site copy is refused

A refusal means a file changed on disk between the moment this backup verified
it and the moment it was about to be uploaded. The backup wrote that file
once, verified it and recorded its SHA-256, and then something else wrote to
it: a disk fault, a second process with access to `BACKUP_DIR`, a person. The
file is not uploaded, not retried, and not rebuilt in that run, because a
changed backup file is the operator's to look at, not the backup's to paper
over. The reasoning is in [ADR 0043](decisions/0043-a-file-that-changed-before-its-off-site-copy-is-refused-and-only-a-resume-rebuilds-it.md).

**Where it shows (in-app backup).** The run is `Failed`. The error appears in
the **Last run failed** box on `/editor/backups` and on the History row. The
row reads **Not verified**, the refused file loses its **Verified** badge in
the **Artifacts** list, and the overview shows its red backup strip. The error names each file and why, for example (one line,
wrapped here):

```text
Off-site copy REFUSED for 1 file: kiln-media-20261108-031700.part02.tar.gz
(changed on disk after this backup verified it (sha256 expected 3b1f0c9a2e41…,
found 8c02d7e5b6f1…); kept as /var/backups/kiln/media/kiln-media-20261108-
031700.part02.tar.gz.refused-20261108-034512). Something other than this backup wrote to the backup
directory: check the disk and anything with access to BACKUP_DIR before
trusting this backup. The local files are kept; Resume retries the off-site
copy and rebuilds any file that changed.
```

Other reasons in the same place: `it is missing`, `it is no longer a regular
file` (a symlink or directory swapped in), `the checksum file changed after it
was written` and `the checksum file is no longer well-formed` (a sidecar). A
copy that rclone itself failed is listed separately, as `Off-site copy FAILED
for N files: <name> (rclone exited 1)`. At most five files are named per list,
then "and N more". The server log has a line per refused file with both full
digests, and the run's log in the database has the rclone output for a failed
copy (redacted).

**With several destinations** ([below](#send-backups-to-several-destinations)),
a file refused at any one of them fails the whole backup, the same way:
destinations earlier in the list have already received their copies, and
those after it are not sent to. A copy that failed rather than was refused
is different: it fails only that destination, and the backup fails only
when it reached none ([When a backup reaches only some
destinations](#when-a-backup-reaches-only-some-destinations)).

**Where it shows (cron).** `backup.sh` stops at the first refusal, exits
non-zero (so `MAILTO` and the missing `BACKUP_PING_URL` ping catch it), prints
the error to stderr after `error: `, and for `backup.sh all` writes it into a
failure manifest, which the panel shows in **Last run failed** (one line,
wrapped here):

```text
REFUSING off-site copy of kiln-media-20261108-031700.part02.tar.gz: its
sha256 changed after this backup verified it (expected 3b1f…, found 8c02…).
Nothing was uploaded for it. It was kept as /var/backups/kiln/media/kiln-media-
20261108-031700.part02.tar.gz.refused-20261108-034512; prune removes it once
it is older than BACKUP_KEEP_DAYS. Something other than this backup wrote to
/var/backups/kiln: check the disk before trusting this backup.
```

(The digests in the real message are full length.) A missing file or a
symlink reads `it is missing or no longer a regular file`. A copy that rclone
itself failed stops the run the same way; its manifest error is only
`backup.sh exited <status> - see the backup log`, and rclone's own output is in
that log.

**What did and did not leave the host.**

- **App:** every other file is still re-hashed and copied, one by one, so the
  destination that refused has everything except the refused files (and any
  whose copy failed).
  A part set missing a part on the remote is not restorable from there:
  `restore.sh` stops with `<sidecar> lists <file>, which is missing from the
  set`.
- **Cron:** files copied before the refusal are on the remote; nothing after it
  was copied, and for `backup.sh all` a refusal during the database phase means
  the media set was never built.
- **Both:** all local files are kept, and the manifest records the refused
  file as not verified and `"offsite": null`. The changed file is kept under
  a new name (below).
- **The sidecars differ slightly.** Cron hashes a sidecar's bytes, so any edit
  to it is caught. The app compares the sidecar's parsed lines with the
  digests and names it recorded, in order: a changed digest, name, line order
  or an extra line is caught, while a change the parser ignores (a blank line,
  one space instead of two before the name, `sha256sum`'s `*` binary marker)
  is not.

**The changed file is kept (#2484).** The moment a file is refused because
its content changed (a checksum sidecar too), it is renamed beside itself to
`<name>.refused-<UTC stamp>`, the stamp being the moment of the refusal, not
the backup's: for example
`media/kiln-media-20261108-031700.part02.tar.gz.refused-20261108-034512`. The
rename keeps the file's bytes and its mtime, which says when it last changed.
The error names where it went, `… found 8c02d7e5b6f1…); kept as
/var/backups/kiln/media/kiln-media-20261108-031700.part02.tar.gz.refused-20261108-034512)`,
and the run's log adds `Kept the refused <name> as <path>; retention removes
it once it is older than <N> days`. Cron's error adds `It was kept as <path>;
prune removes it once it is older than BACKUP_KEEP_DAYS.` A file refused as
missing, or as no longer a regular file, has nothing to keep. If the rename
itself fails (a read-only directory, say), the file stays where it is and the
run's log says `Couldn't keep the refused <name> aside (<reason>); it is still
at <path>. Move it out of BACKUP_DIR before you Resume`; cron prints `warning:
could not keep <name> aside; it is still at <path>`.

Nothing reads a kept file as a backup: not History, `backup.sh verify`,
`restore.sh` (a stamp prefix or one part never picks it up), the cron prune's
units or the off-site copies. Its stamp still counts as in use, so no new
backup takes it. Both the app's retention and `backup.sh prune` delete it once
it is older than `BACKUP_KEEP_DAYS` counted from **both** its mtime and the
refusal stamp in its name, so a file that changed long before it was refused
is still kept that long after the refusal. A refusal stamp that is not a real
moment, or more than a day ahead, counts for nothing. To remove it sooner,
delete it by hand once you are done with it: `rm <path>`.

Don't restore from a kept `.refused-` file. Its name is not one `restore.sh`
recognizes, so given one by path it treats it as a dump or archive Kiln did not
name: there is no sidecar to check it against, and it only warns, unless
`RESTORE_REQUIRE_CHECKSUM=1`, which refuses it.

A resume (or a retried step) that finds a file it recorded no longer matching
its recorded SHA-256, for example a media part that changed between its archive
and the checksum step, or the database's `.sha256` file beside a dump it
reuses, keeps it the same way before rebuilding or rewriting it, and says so on
the run: `<name> no longer matched the sha256 this backup recorded for it:
kept as <path>, and rebuilt`. If it can't be kept, the resume does not rebuild
over it: the run fails with `Couldn't keep the changed <name> aside (<reason>),
so it was not rebuilt: it is still at <path>. Move it out of BACKUP_DIR, then
Resume.` (The media `.sha256` file is rewritten on a resume without this
check: a rebuilt part changes it legitimately.)

**What to check.** Look at the disk (`dmesg`, SMART, filesystem errors) and at
anything else that can write to `BACKUP_DIR`: a second cron entry or host, a
sync job pointed the wrong way, a restore unpacked into it. Compare the kept
file with the digest the error names (`sha256sum <path>`).

**Then retry.**

1. The changed file is normally already kept aside, and a resume leaves it
   alone. If the run's log says it couldn't be kept, move it out of
   `BACKUP_DIR` yourself first; a resume that can't keep it fails rather than
   rebuild over it. If you need a kept file for longer than
   `BACKUP_KEEP_DAYS`, copy it out of `BACKUP_DIR`.
2. **App:** open **Backups** as a platform admin and
   click **Resume** on the failed History row (see [Interrupted? Resume
   it.](#media-backups-in-parts-2218)). Files that still match `state.json`
   are reused, and only a file that changed (or was replaced by a symlink or
   other non-regular file) is rebuilt. A rebuilt dump is a fresh `pg_dump`,
   taken at resume time. Every file is re-hashed and copied off-site again;
   rclone skips a file the remote already holds unchanged. A destination added
   on the **Destinations** tab is not sent a file this backup already sent it
   with the same SHA-256 (its log line reads "`<file>` was already copied to
   `<destination>`; not sent again"); `BACKUP_RCLONE_REMOTE` is sent every
   file again, as it always was. The row goes back to
   `Running` and ends `Succeeded`, or `Failed` again and still resumable. A
   database-only backup (S3 media adapter, or no media directory) resumes the
   same way.
3. **Cron:** run `backup.sh all` again (or wait for the next run). Cron has no
   resume; the next run is a new stamp.

A copy that failed (rather than was refused) is retried the same way, after
fixing what rclone reported: usually the remote's name, its credentials in
`rclone.conf`, or the network. With several destinations that applies only
when none was reached. A backup that reached some succeeded, so it is not
resumable: click **Re-send** on its row to send it to the destinations it
missed ([Re-send a partly off-site backup](#re-send-a-partly-off-site-backup)),
or let the next backup send to every destination again.

### Send backups to several destinations

An in-app backup keeps its files in `BACKUP_DIR` and, when it is set,
copies them to `BACKUP_RCLONE_REMOTE`. On the **Destinations** tab of the
Backups page a platform admin adds more places to copy them to (#2220): a
directory on this server (a NAS mount, a second disk), a remote already
named in rclone's configuration, an S3-compatible bucket, a folder on an
SFTP server or a WebDAV server, or a kind a plugin adds. Each backup is
then sent to every enabled destination, one after another, and a
destination that fails doesn't stop the others.

Destinations are used by **in-app backups only**. Cron (`scripts/backup.sh`)
never reads them, and still copies only to `BACKUP_RCLONE_REMOTE`.

**Before you start:** a running release with the `add_backup_destinations`
and `backup_run_destinations` migrations applied, a platform admin account,
and what the kind of destination needs:

- **Directory on this server:** `BACKUP_LOCAL_DESTINATION_ROOTS` set on
  every node, and the directory there on every node
  ([Let backups be written to a directory on this server](#let-backups-be-written-to-a-directory-on-this-server)).
- **Rclone remote:** the remote defined in rclone's own configuration on
  every node, as for `BACKUP_RCLONE_REMOTE`
  ([It needs the client tools in the image](#it-needs-the-client-tools-in-the-image)):
  an `rclone.conf` named by `RCLONE_CONFIG`, or `RCLONE_CONFIG_<NAME>_*`
  variables. The form takes only the remote's name, so no credential is
  stored in Kiln's database.
- **S3-compatible storage:** a bucket and an access key for it, and
  `BACKUP_S3_PRIVATE_HOSTS` for a store on your own network
  ([Back up to S3-compatible storage](#back-up-to-s3-compatible-storage)).
- **SFTP server:** an account on the server, its host key fingerprint, the
  `add_backup_destination_host_key` migration, and
  `BACKUP_SFTP_PRIVATE_HOSTS` for a server on your own network. Its fields
  and the host-key step are in
  [Back up to an SFTP server](#back-up-to-an-sftp-server).
- **WebDAV server:** the folder's `https://` URL, an account and its
  password, and `BACKUP_WEBDAV_PRIVATE_HOSTS` for a server on your own
  network ([Back up to a WebDAV server](#back-up-to-a-webdav-server)).

1. Open **Backups** (`/editor/backups`) and click the **Destinations** tab.
   The page is headed **Backup destinations**. When `BACKUP_RCLONE_REMOTE`
   is set, it is listed first, with its remote (credentials masked) and the
   badge "From BACKUP_RCLONE_REMOTE — change it in the server's
   environment". It can't be edited or removed here, and what you add is
   sent to as well as it, never instead of it. Its **Test** (#2952) runs the
   same check as a stored Rclone remote's (step 5); the result shows on its
   row until you leave the page, and is not in the security log, since
   nothing is stored for it. Neither shows the remote's credentials. With no destination at
   all, the list reads "No off-site destination: backups stay on this server
   only."
2. Click **Add a destination**. Under **What kind of destination?** pick
   **Directory on this server**, **Rclone remote**, **S3-compatible
   storage**, **SFTP server**, **WebDAV server**, or a plugin's kind.
   **Directory on this server** is missing, with "A directory on this server
   can be added once BACKUP_LOCAL_DESTINATION_ROOTS lists where it may
   write.", until that variable is set.
3. Fill in the form:

   | Field | What it takes |
   |---|---|
   | **Name** | Required, unique, at most 80 characters. History and the alarm name the destination by it. |
   | **Path** (Directory on this server) | An absolute directory under one of `BACKUP_LOCAL_DESTINATION_ROOTS`, for example `/mnt/nas/kiln`. It need not exist yet below the root; it is created, mode 0700. |
   | **Remote name** (Rclone remote) | The name of a remote in rclone's configuration, without the colon: `nas`, not `nas:`. |
   | **Path** (Rclone remote) | Optional. The directory on that remote, for example a bucket and prefix: `kiln-backups/site`. |
   | **Enabled** | Ticked, backups are sent to it; unticked, it is kept but skipped. |
   | **Delete its old backups (retention)** | Ticked by default: prune it after each backup reaches it ([Retention on a destination](#retention-on-a-destination)). |

   A plugin's kind shows its own fields, each labeled by its name. A
   secret field is a password box that is never filled in again; on Edit,
   leaving it blank keeps the stored value.
4. Click **Save destination**. The button reads **Checking…** while the
   destination is validated: a directory against the rules
   [below](#let-backups-be-written-to-a-directory-on-this-server), a remote
   name against `rclone listremotes` on this node. Then "Destination added."
   appears, and the destination is a row in the list, with its kind, where
   it writes, a **Prunes its old backups** badge, and "Not tested yet".
5. Click **Test** on the row. It reads **Testing…** while it writes a small
   `kiln-test-<random>.txt` under `.kiln-test/` at the destination, reads it
   back and deletes it, at most 30 seconds. Then "NAS: the test passed (on
   kiln@node1)." and the row reads "Last test passed 2026-11-15 10:42 UTC on
   kiln@node1". A failure is "NAS: the test failed (on kiln@node1): …", with
   the reason. The test runs on the node serving the page. A backup's copy
   runs on the node that has the backup's directory, which can be another
   node, so on a cluster test what that node sees by taking a backup.
6. Go back to the **Backups** tab and click **Back up now**. While the
   backup is sent to more than one destination, the progress line reads, for
   example, "Copying off-site (2 of 3: NAS)". When it finishes, its History
   row has a chip per destination ("NAS · ok"), and **Where backups go**
   lists each destination under **Last in-app backup off-site**.

The arrows on each row (**Move NAS up**, **Move NAS down**) set the order
the stored destinations are sent to, always after `BACKUP_RCLONE_REMOTE`.
**Disable** keeps a destination without sending to it. At most eight can be
enabled at once, because the backup holds the cluster's backup lock while
it sends to each in turn; two admins enabling the eighth at the same moment
get one save and one "at most 8 destinations can be enabled" (#2952). **Delete** asks "Delete the destination NAS?
Backups stop being sent to it; the files already there stay, and are no
longer pruned."

**A form opened before someone else's change saves nothing.** When the
destination was renamed, enabled, disabled or otherwise saved after you
clicked **Edit** (by another admin, or in another tab), **Save destination**
keeps the form open with "This destination was changed since you opened
it, so nothing was saved. Cancel, then edit it again to see the change."
(#2952). A **Test**, or moving rows with the arrows, doesn't count as a
change. **Enable** or **Disable** clicked on a row that changed in the same
instant says "That destination was changed meanwhile. Nothing was saved;
try again."

**Coming from the setup page.** The setup page's off-site step
([Set up backups](#set-up-backups)) links here as
`/editor/backups/destinations?new=<kind>&return=setup`:

- `new=<kind>` opens the form for that kind, as clicking **Add a
  destination** and then the kind would. Only a kind the tab offers opens
  anything, it never replaces a form already open, and it opens once per
  visit: a form you close stays closed. While the console shares an origin
  it is refused like the click.
- `return=setup` shows "You came here from backup setup. Once a destination
  is saved and enabled, you go back to it. An SFTP destination is saved
  disabled: check and trust its host key, then enable it." with **Back to
  setup**. A **Save destination** or **Enable** that leaves the destination
  enabled then takes you to `/editor/backups/setup`. Any other `return`
  value is ignored; it is never used as an address.

**Where a destination writes can't be changed.** On **Edit**, the location
fields (a directory's **Path**; a remote's **Remote name** and **Path**; an
S3 destination's **Endpoint**, **Bucket** and **Prefix**; a WebDAV
destination's **Folder URL** and **Username**) are read-only, with "Where a destination writes can't be changed. To move
it, add a new destination and delete this one." Retention deletes only what
this server's backup directory sent to a destination, recorded against the
destination itself, so
letting it point somewhere new would let it delete what it never sent
there ([ADR 0064](decisions/0064-retention-on-a-backup-destination-deletes-only-what-this-installation-sent-there.md)).
For the same reason a new destination may not be, contain or sit inside
`BACKUP_RCLONE_REMOTE` or another destination. That check compares rclone
remote names and paths, and S3 endpoints, buckets and prefixes, so an rclone
`alias` remote, or one bucket reached through two host names, can't be
caught: don't point two destinations at one place. An S3 endpoint that is a
bucket's own address on a known store, such as
`https://kiln.s3.amazonaws.com`, is refused for a new destination, and one
stored before that refusal (#3141) is compared as each place it may write
([Retention on an S3 bucket](#retention-on-an-s3-bucket)).

Every add, change, delete and Test is in the
[instance security log](security-events.md#the-instance-log)
(`backup_destination_created`, `backup_destination_changed`,
`backup_destination_deleted`, `backup_destination_tested`), with the
destination's name and kind but never where it writes or a secret. The
staging scrub deletes every destination (`backup_destinations_purged`), so
a clone neither holds production's credentials nor sends to production's
destinations ([staging-environments.md](staging-environments.md)).

### Let backups be written to a directory on this server

A **Directory on this server** destination writes only under a directory
the operator lists in `BACKUP_LOCAL_DESTINATION_ROOTS`, so that a form in
the console can't put a database dump where the app serves files, or over
what it backs up. Set it in the app's environment on every node, for
example:

```bash
BACKUP_LOCAL_DESTINATION_ROOTS=/mnt/nas/kiln,/mnt/disk2/kiln-backups
```

- Comma-separated absolute directories; blank entries are ignored.
- **One unusable entry drops the whole list.** A relative path or one with
  a `..` segment makes the app warn at boot and offer no Local destination
  at all, rather than keep the other entries: a typo must not change where a
  dump may be written.
- Unset or blank, Local destinations aren't offered, and each backup records
  a stored one failed, its files' reason "Local destinations are off:
  BACKUP_LOCAL_DESTINATION_ROOTS is not set".
- Read in production and in development; `scripts/backup.sh` doesn't read
  it.

A destination's directory must be a root or inside one, and every time a
backup writes, lists or deletes there, on whichever node runs it, it is
checked again that:

- no component of its path, from `/` down, is a symbolic link;
- it is not inside, equal to, or above `BACKUP_DIR`, `MEDIA_DIR`,
  `priv/static`, or the public or private uploads directory;
- the root exists on that node (a root that was unmounted is refused, not
  written into).

Files land as `BACKUP_DIR` lays them out, `db/` and `media/` under the
destination's directory, mode 0600; a directory it has to create is made
mode 0700, and one that exists is left as it is. Each is
written as `<name>.<job>-<attempt>.partial` (the backup step's own
temporary name), hashed again and compared with the SHA-256
the backup verified, and only then renamed, under the backup lock and only
while that step still holds it, so a file that doesn't match
never appears under its real name, and a step that outlived its Cancel never
replaces the resumed backup's copy (#3041). A temporary file left by a node
that stopped mid-copy is removed by the next copy to that destination, of any
file, once it is an hour old. A file already in place with the same
size and SHA-256 is not copied again: the size is compared first, and only
a file of the right size is read whole to hash it, so a resend reads a
large media part back from the mount once instead of writing it
([Resumable uploads](#resumable-uploads)). Mount the same storage at the same path
on every node that can run backups: a node where the directory is missing
fails that destination for the backups it runs.

### Back up to S3-compatible storage

A destination of the kind **S3-compatible storage** sends each in-app
backup straight to a bucket over the S3 API (#2221): AWS S3, Cloudflare R2,
Backblaze B2, Wasabi, or a MinIO or Garage you run yourself. Unlike an
**Rclone remote**, it needs nothing in the image and nothing in rclone's
configuration: the form takes the endpoint, the bucket and a key pair, and
Kiln talks to the store itself. Large files go up in parts and resume where
they stopped ([Resumable uploads](#resumable-uploads)).

**Before you start:**

- a running release with the `add_backup_destinations`,
  `backup_run_destinations` and `add_backup_uploads` migrations applied, and
  a platform admin account;
- a bucket, and an access key that may use it
  ([Give the key only what it needs](#give-the-key-only-what-it-needs));
- for a store on your own network or reached over `http://`, its host name
  in `BACKUP_S3_PRIVATE_HOSTS` on every node
  ([Reach a store on your own network](#reach-a-store-on-your-own-network)).

1. Open **Backups** (`/editor/backups`), click the **Destinations** tab, then
   **Add a destination**.
2. Under **What kind of destination?** pick **S3-compatible storage**. The
   form shows the fields below, and under them "Uploads resume after an
   interruption." (#3084) and the hint "Add a lifecycle rule to the bucket
   that aborts incomplete multipart uploads after a few days: Kiln aborts
   the uploads it recorded, but not one a crash left before it could record
   it."
3. Fill in the form. The values for each provider are in
   [Settings for each provider](#settings-for-each-provider).

   | Field | What it takes |
   |---|---|
   | **Name** | Required, unique, at most 80 characters, for example `Offsite S3`. |
   | **Endpoint** | The store's service URL, scheme and host only (a port is allowed, a path is not): `https://s3.us-east-1.amazonaws.com`. Not a bucket's own address such as `https://kiln-backups.s3.us-east-1.amazonaws.com`: the bucket goes in **Bucket** ([Settings for each provider](#settings-for-each-provider)). Must be `https://` unless `BACKUP_S3_PRIVATE_HOSTS` lists the host. |
   | **Region** | The bucket's region, lowercase letters, digits and `-`: `us-east-1`, `auto` for R2. |
   | **Bucket** | The bucket's name, 3 to 63 lowercase letters, digits, dots and hyphens. |
   | **Prefix** | Optional. A folder in the bucket to keep the backups under, for example `kiln/site`. Slashes at either end are dropped; no `.` or `..` segment. |
   | **Path style** | Ticked, the bucket goes in the URL's path (`https://host/bucket/…`) rather than its host name (`https://bucket.host/…`). Tick it for MinIO and Garage. A bucket name with a dot, or an endpoint that is an IP address, is always addressed this way. Under it: "Required for a private host unless <bucket>.<host> is listed in BACKUP_S3_PRIVATE_HOSTS." Unticked, Kiln connects to `<bucket>.<host>`, and that name must be listed too ([Reach a store on your own network](#reach-a-store-on-your-own-network)). |
   | **Access key ID** | The access key's id. A password box: stored encrypted and never shown again. |
   | **Secret access key** | The secret. The same: stored encrypted and never shown again. |
   | **Enabled**, **Delete its old backups (retention)** | As for every destination ([above](#send-backups-to-several-destinations)). |

4. Click **Save destination**. While it reads **Checking…**, Kiln checks the
   settings and looks the endpoint up in DNS (the host it will connect to:
   `<bucket>.<host>` unless path-style). It does not contact the store yet.
   Then "Destination added." appears, and the row reads, for example,
   `s3://kiln-backups/kiln/site (s3.us-east-1.amazonaws.com)`.
5. Click **Test** on the row. In at most 30 seconds it:
   1. checks the bucket (`HeadBucket`), and compares the store's clock with
      this server's;
   2. lists one key under the prefix;
   3. writes `kiln-test-<random>.txt` under `<prefix>/.kiln-test/`, reads it
      back and deletes it (the delete is tried even when the read fails).

   "Offsite S3: the test passed (on kiln@node1)." means a backup can be sent
   there. A failure names the step that failed, for example "Offsite S3: the
   test failed (on kiln@node1): checking the bucket: the bucket does not
   exist" ([What can go wrong with an S3 destination](#what-can-go-wrong-with-an-s3-destination)).
6. Click **Back up now** on the **Backups** tab. When it finishes, the
   History row has the chip "Offsite S3 · ok", and the bucket holds
   `kiln/site/db/kiln-db-<stamp>.dump` and its `.sha256`, and the media
   files under `kiln/site/media/`, laid out as in `BACKUP_DIR`.

The endpoint, bucket and prefix can't be changed after saving, as for every
destination's location; the region, **Path style** and the keys can. On
**Edit**, leave a key blank to keep the stored one.

<a id="give-the-key-only-what-it-needs"></a>

#### Give the key only what it needs

Create a key for Kiln alone, allowed on this bucket and nothing else. It
needs six permissions:

| Permission | Used for |
|---|---|
| `s3:ListBucket` | The Test's `HeadBucket` and listing, retention's listing, and telling a missing file from a refused one. Without it a store answers `403`, not `404`, for a file that isn't there, so every upload reads as refused access. |
| `s3:PutObject` | Uploading, in one request or in parts. |
| `s3:GetObject` | The Test's read-back, and checking whether a file is already there. |
| `s3:DeleteObject` | Retention, and removing the Test's file. |
| `s3:AbortMultipartUpload` | Aborting an upload Kiln recorded and no longer needs. |
| `s3:ListMultipartUploadParts` | Checking what the store holds before resuming an upload. |

An AWS IAM policy for the bucket `kiln-backups` and the prefix `kiln/site`:

```json
{
  "Version": "2012-10-17",
  "Statement": [
    {
      "Sid": "KilnBackupsBucket",
      "Effect": "Allow",
      "Action": "s3:ListBucket",
      "Resource": "arn:aws:s3:::kiln-backups"
    },
    {
      "Sid": "KilnBackupsObjects",
      "Effect": "Allow",
      "Action": [
        "s3:PutObject",
        "s3:GetObject",
        "s3:DeleteObject",
        "s3:AbortMultipartUpload",
        "s3:ListMultipartUploadParts"
      ],
      "Resource": "arn:aws:s3:::kiln-backups/kiln/site/*"
    }
  ]
}
```

Grant `s3:ListBucket` on the whole bucket, without an `s3:prefix`
condition: `HeadBucket`, and the listing Kiln makes to explain a refused
`HEAD`, are not limited to the prefix. Wasabi and MinIO take the same
policy document. On R2 and B2, give the key read and write access to this
bucket only (below).

That policy is for a bucket without versioning. For a bucket that keeps
versions there are two other policies, and they pull in opposite directions:

| Policy | Adds or removes | Use it when |
|---|---|---|
| [Kiln prunes versions](#let-kiln-remove-old-versions) | adds `s3:ListBucketVersions` and `s3:DeleteObjectVersion` | the bucket keeps versions and you want Kiln's retention to free the space. |
| [No delete](#a-ransomware-resistant-setup) | removes `s3:DeleteObject`, and adds neither of the two | the off-site copy must survive a server that has been taken over. Retention is then a lifecycle rule's job, not Kiln's. |

<a id="settings-for-each-provider"></a>

#### Settings for each provider

The endpoint is the store's service endpoint, never a bucket's own address
with the bucket's name in front of the host. On the stores Kiln knows to
address a bucket that way (AWS S3 in all its endpoint forms, including the
China regions, Cloudflare R2, Backblaze B2, Wasabi, Scaleway, OVHcloud,
Akamai (Linode) Object Storage, DigitalOcean Spaces and Google Cloud
Storage), such an endpoint is refused on save with the service endpoint to
use instead. An endpoint on any other host, such as a MinIO or Garage you
run, is never refused, whatever its name.

| Provider | Endpoint | Region | Path style |
|---|---|---|---|
| AWS S3 | `https://s3.<region>.amazonaws.com`, for example `https://s3.eu-west-1.amazonaws.com` | the bucket's region, `eu-west-1` | off |
| Cloudflare R2 | `https://<account id>.r2.cloudflarestorage.com` (`<account id>.<jurisdiction>.r2.cloudflarestorage.com` for a bucket in the `eu`, `fedramp` or `us` jurisdiction) | `auto` | off |
| Backblaze B2 | `https://s3.<region>.backblazeb2.com`, for example `https://s3.us-west-004.backblazeb2.com` (the bucket's "Endpoint" in B2's console) | the region in that host, `us-west-004` | off |
| Wasabi | `https://s3.<region>.wasabisys.com`, for example `https://s3.us-central-1.wasabisys.com` | the bucket's region, `us-central-1` | off |
| MinIO on your network | `http://minio.lan:9000`, or `https://` if it has a certificate | `us-east-1` unless you set another in MinIO | on |
| Garage on your network | `http://garage.lan:3900` | the `s3_region` in Garage's config (`garage` in its sample config) | on |

- **AWS S3.** Use the regional endpoint of the bucket's region. A bucket in
  another region than the one you enter fails at once, with the region the
  store names: "the bucket is in the region eu-west-1; set the region (and
  endpoint) to match". Use the policy above.
- **Cloudflare R2.** Create an R2 API token with **Object Read & Write**,
  limited to the bucket; it gives an access key id and a secret access key.
  The region is always `auto`.
- **Backblaze B2.** Create an application key limited to the bucket, with
  read and write access. The **keyID** is the access key and the
  **applicationKey** the secret.
- **Wasabi.** Create an access key for a sub-user with the policy above.
  Wasabi may bill a deleted object for a minimum storage period, so
  retention's deletes don't lower the bill right away; check your plan.
- **MinIO or Garage** on your own network: see the next section.

<a id="reach-a-store-on-your-own-network"></a>

#### Reach a store on your own network

The endpoint is typed into a form, so Kiln treats it as it treats a webhook
URL: by default it must be `https://`, and its host must resolve only to
public addresses. To allow a MinIO or Garage on your network, the operator
lists its host in `BACKUP_S3_PRIVATE_HOSTS`, on every node:

```bash
BACKUP_S3_PRIVATE_HOSTS=minio.lan
```

and the destination uses `http://minio.lan:9000`, region `us-east-1`, with
**Path style** ticked.

- **List the name Kiln connects to.** With **Path style** ticked that is the
  endpoint's host, `minio.lan`. Without it, it is `<bucket>.<host>`, for
  example `kiln-backups.minio.lan`, which must then be listed instead (and
  resolve). Listing a host opens none of its subdomains. Ticking **Path
  style** is usually simpler.
- **Exact names only**, comma-separated, case-insensitive. An IP address
  works too (`10.0.0.5`, or `fd12::5` for `http://[fd12::5]:9000`). An entry
  with a scheme, a port, a path or a `*` is ignored.
- **A listed host may** use `http://`, resolve to a private or loopback
  address, and be a `localhost`, `.local` or `.internal` name.
- **Nothing opens** a link-local or cloud-metadata address
  (`169.254.0.0/16`, `fe80::/10`, `fd00:ec2::254`), including one reached
  through a NAT64 (`64:ff9b::/96`) or 6to4 (`2002::/16`) address, nor a
  metadata host name such as `metadata.google.internal`.
- It is read in every environment, so a MinIO in development works as in
  production. `scripts/backup.sh` doesn't read it
  ([environment-variables.md](environment-variables.md#in-app-backups-484)).

The address is checked when the destination is saved and again before every
call, and each call connects to the address it checked, so a name that
starts resolving somewhere else is refused rather than followed. A redirect
from the store is never followed either. Two limits follow from the DNS
lookup:

- **A name that doesn't resolve can't be saved.** Save looks it up on the
  node serving the page, so a store only the backup nodes can resolve must
  be resolvable there too.
- **A host name with only IPv6 (AAAA) addresses can't be saved:** it reads
  as not resolving. Give the store an IPv4 address, or enter its IPv6
  address as the endpoint (`https://[2001:db8:1::5]`).

Why the policy is this one is in
[ADR 0069](decisions/0069-an-admin-entered-backup-endpoint-is-pinned-per-call-and-only-the-operator-opens-private-hosts.md).

<a id="set-a-lifecycle-rule-for-unfinished-uploads"></a>

#### Set a lifecycle rule for unfinished uploads

A file of 16 MiB or more goes up as a multipart upload. Until it is
completed or aborted, the parts sent so far cost storage, and they don't
show in a normal listing. Kiln aborts the uploads it recorded when they are
no longer needed ([When Kiln aborts an upload](#resumable-uploads)), but
never one it has no record of: an upload cut off before its first
checkpoint was saved, one on a destination you deleted, one whose record a
database restore lost. Add a lifecycle rule to the bucket as the backstop.
On AWS, with the AWS CLI:

```json
{
  "Rules": [
    {
      "ID": "abort-incomplete-multipart-uploads",
      "Status": "Enabled",
      "Filter": { "Prefix": "kiln/site/" },
      "AbortIncompleteMultipartUpload": { "DaysAfterInitiation": 7 }
    }
  ]
}
```

```bash
aws s3api put-bucket-lifecycle-configuration \
  --bucket kiln-backups --lifecycle-configuration file://lifecycle.json
```

This replaces the bucket's whole lifecycle configuration: if it has rules
already, add this one to them (`aws s3api get-bucket-lifecycle-configuration`
shows them). Keep it to four days or more, so it never aborts an upload
Kiln could still resume. Other providers set the same rule in their console
or through the same API call, where they support it; check theirs.

<a id="how-an-upload-to-s3-works"></a>

#### How an upload to S3 works

- **A file already there is not sent again.** Before each upload Kiln asks
  for the object (`HEAD`). One with the same size and the same
  `x-amz-meta-kiln-sha256` metadata is recorded as sent.
- **Files under 16 MiB** (the dumps' `.sha256` sidecars, a small database)
  go in one request, with `Content-MD5`, so the store checks what arrived.
- **Larger files** go in parts of at least 16 MiB, one after another, each
  with `Content-MD5`; a file that would need more than 9,000 parts gets
  larger parts, in whole MiB. Each acknowledged part is recorded. Before the
  upload is completed, the file's SHA-256, computed while reading the parts,
  must equal the one the backup verified, and after it is completed Kiln
  reads the object's size and `x-amz-meta-kiln-sha256` back to confirm.
- **Resuming** asks the store which parts it holds (`ListParts`) and checks
  them against the record, by part number, ETag and size. ETags are not
  assumed to be MD5s, so a bucket with SSE-KMS or MinIO's encryption resumes
  as well. Anything that doesn't match aborts that upload and starts the
  file over.
- **Every object carries `x-amz-meta-kiln-sha256`**, the file's SHA-256.
  A multipart object's ETag is not its MD5, so check a download against
  this metadata or the backup's `.sha256` file, not the ETag.
- **A file over 5 TiB** (S3's largest object) is refused before anything is
  sent.

**Failures.** A request that fails for a reason that may pass (a `5xx`,
`SlowDown`, a `429`, a timeout, a dropped connection, any `4xx` Kiln has no
rule for) is retried up to six times in all, after a random wait of up to
1, 2, 4, 8 and 16 seconds, and no retry starts within
30 seconds of the step's deadline. A failure no retry fixes fails the
destination at once, without the backup's other attempts
([Resumable uploads](#resumable-uploads)): refused credentials, a missing
bucket, the wrong region, a clock more than five minutes off the store's,
a part or a file the store refuses (`InvalidPart`, `EntityTooLarge`), a file
over 5 TiB. Kiln writes its own sentence for each, naming the store's error
code; it never shows the text a store sends with it.

Each request emits the `[:kiln_cms, :backups, :s3, :request]` telemetry
event, with its `duration`, `operation`, `method`, `status` and `class`
(`:ok`, `:transient`, `:permanent`, …), and never a key, a URL, a header or
a body.

<a id="retention-on-an-s3-bucket"></a>

#### Retention on an S3 bucket

Retention works as on any destination
([Retention on a destination](#retention-on-a-destination)), with these
limits:

- **Not while `BACKUP_RCLONE_REMOTE` is set.** An rclone remote can name the
  same bucket under any name, so Kiln can't tell that the two don't overlap.
  Each pass is skipped with "can't confirm it doesn't overlap
  BACKUP_RCLONE_REMOTE; nothing was deleted", as for a plugin's destination
  ([ADR 0064](decisions/0064-retention-on-a-backup-destination-deletes-only-what-this-installation-sent-there.md)).
  Untick retention on the S3 destination and use a lifecycle rule, or unset
  `BACKUP_RCLONE_REMOTE`.
- **Two S3 destinations overlap** when they have the same endpoint host and
  port (case and the default port ignored) and the same bucket, and one
  prefix is inside the other. Such a destination can't be saved.
- **A bucket of the same name on another host blocks retention on both.**
  One bucket answers to many names: `s3.amazonaws.com` and
  `s3.us-east-1.amazonaws.com`, an R2 account's jurisdiction hosts, a MinIO
  by name and by IP address. Kiln can't tell those from two stores that
  each hold a bucket of that name, so two S3 destinations with the same
  bucket name and one prefix inside the other are not pruned, whatever
  their hosts and ports ([#3088](https://github.com/The-Verscienta/kiln_cms/issues/3088)).
  Such a destination can still be saved. The row shows **Not pruned:**
  "another S3 destination uses a bucket of the same name; the app can't
  tell whether it is the same store". Give the two separate prefixes, or
  untick retention on both and use a lifecycle rule.
- **An endpoint that names a bucket is read as every place it may write.**
  A destination saved before such endpoints were refused (#3141), with
  the endpoint `https://kiln.s3.amazonaws.com`, the **Bucket** `site` and
  the **Prefix** `a`, writes into the bucket `kiln` under `site/a/` with
  **Path style** ticked, and into the bucket `site.kiln` under `a/` with
  it unticked. The overlap check takes both, and the destination overlaps
  another one if either does: retention on both is skipped with "it
  overlaps another backup destination" (on the same service host and
  port), or the "bucket of the same name" line above (on another host of
  the store). Disabling either destination, or unticking its retention,
  doesn't clear it, since the files are still there. Delete one of the two;
  to keep the one with a bucket in its endpoint, move it
  ([Move a destination off an endpoint that names its bucket](#move-a-destination-off-an-endpoint-that-names-its-bucket)).
- **In a bucket that keeps versions, Kiln deletes the versions too**, when
  the key lets it ([below](#let-kiln-remove-old-versions)).
- **Object Lock keeps locked versions** until their retention date. Kiln
  leaves a locked backup whole and says so
  ([below](#when-the-store-keeps-a-backup)).

<a id="let-kiln-remove-old-versions"></a>

##### Let Kiln remove old versions

In a bucket with versioning on, deleting a file deletes nothing. The store
adds a delete marker, the file leaves the listing, and every version of it
stays and is billed. That used to be all Kiln's retention did there
(#3918).

Now, when retention deletes a backup from an S3 destination, it removes
that backup's own versions:

1. It lists the versions of each file of the backup (`ListObjectVersions`),
   and takes only the entries whose key is exactly that file.
2. It deletes the older versions and any delete markers, each by its
   version id.
3. Only when all of those are gone, it deletes the current version, by its
   version id. It never sends a delete without a version id, so it adds no
   delete marker.
4. It lists the file's versions once more. If any are left, the run's log
   says so.

It only ever touches the files of a backup retention chose. It never
deletes by prefix.

For this the key needs two more permissions:

| Permission | On | Used for |
|---|---|---|
| `s3:ListBucketVersions` | the bucket | Listing a file's versions. |
| `s3:DeleteObjectVersion` | the objects | Deleting one version by its id. |

```json
{
  "Version": "2012-10-17",
  "Statement": [
    {
      "Sid": "KilnBackupsBucket",
      "Effect": "Allow",
      "Action": ["s3:ListBucket", "s3:ListBucketVersions"],
      "Resource": "arn:aws:s3:::kiln-backups"
    },
    {
      "Sid": "KilnBackupsObjects",
      "Effect": "Allow",
      "Action": [
        "s3:PutObject",
        "s3:GetObject",
        "s3:DeleteObject",
        "s3:DeleteObjectVersion",
        "s3:AbortMultipartUpload",
        "s3:ListMultipartUploadParts"
      ],
      "Resource": "arn:aws:s3:::kiln-backups/kiln/site/*"
    }
  ]
}
```

> **Warning:** with `s3:DeleteObjectVersion`, on a bucket without Object
> Lock, whoever steals this key can destroy every version of every backup
> under the prefix. Versioning then protects against a mistake, not against
> a server that has been taken over. If the off-site copy must survive
> that, use the [no-delete policy](#a-ransomware-resistant-setup) instead.

Grant both permissions or neither:

- **Neither** (the six-permission policy above): Kiln deletes as before, one
  `DeleteObject` per file. In a bucket that keeps versions, the run's log
  then says "Retention on Offsite S3 took 6 file(s) of 3 backup(s) out of
  the listing, but the bucket still holds versions of them …", and those
  backups are not counted in the run's pruned count. Add the lifecycle rule
  below. In a bucket without versioning nothing changes.
- **Only `s3:ListBucketVersions`**: Kiln sees the versions and is refused
  when it deletes them, so it keeps every backup
  ([below](#when-the-store-keeps-a-backup)). It does not fall back to a
  plain delete, which would add a marker over a version that may be locked.

A store with no versions call (it answers `NotImplemented` or
`MethodNotAllowed`) is asked once per retention pass, not retried, and
pruned as before.

Kiln removes the versions of what it prunes from now on. It does not go
back for versions an earlier release left behind a delete marker, or for
the versions each **Test** leaves under `<prefix>/.kiln-test/`. A lifecycle
rule removes those. Add it to the bucket's rules
([how](#set-a-lifecycle-rule-for-unfinished-uploads)):

```json
{
  "ID": "expire-noncurrent-backup-versions",
  "Status": "Enabled",
  "Filter": { "Prefix": "kiln/site/" },
  "NoncurrentVersionExpiration": { "NoncurrentDays": 30 },
  "Expiration": { "ExpiredObjectDeleteMarker": true }
}
```

It deletes a version 30 days after a newer one replaced it, and a delete
marker once no version is left under it.

<a id="when-the-store-keeps-a-backup"></a>

##### When the store keeps a backup

A store can refuse to delete a backup that retention chose. Kiln then
leaves that backup whole, does not record it as pruned, goes on with the
next one, and tries again after the next backup. The pass is not a failure:
no retention warning appears on the Backups page, and the destination's
chip stays "ok". The run's log names what stayed and why:

| Log line (after "Retention on Offsite S3 left 2 old backup(s) the store would not delete: db 20261101-031700, …") | Meaning |
|---|---|
| "A version of each is locked (Object Lock), or the key may not delete versions (s3:DeleteObjectVersion). …" | The store refused to delete a version. Under Object Lock this is expected until the lock ends; then the next pass removes the backup, or the bucket's lifecycle rule does. Without Object Lock, the key has `s3:ListBucketVersions` but not `s3:DeleteObjectVersion`: grant both or neither. |
| "The key may not delete there (s3:DeleteObject). …" | The key has no delete permission, as in the [no-delete policy](#a-ransomware-resistant-setup). Let a lifecycle rule expire old backups and untick **Delete its old backups (retention)**, or let the key delete. |
| "The store's list of versions doesn't show them, though they are there, …" | The store listed no version of a file that exists. Kiln can't tell what a delete would leave behind, so it leaves the file. A lifecycle rule removes it. |

When a backup has several files and the store keeps one of them, the files
deleted before it are recorded as pruned and the rest are left. The log
then counts that backup "in part": "removed 3 file(s): 1 backup(s) in full,
1 in part".

Kiln never asks the store to override a lock: it sends no
governance-bypass header, and the key should not hold
`s3:BypassGovernanceRetention`.

Each backup the store keeps is counted in
`kiln_cms_backups_retention_store_kept_count`
([observability.md](observability.md)).

<a id="a-ransomware-resistant-setup"></a>

#### A ransomware-resistant setup

> **Not yet tested on real buckets.** This section follows AWS's
> documentation and Kiln's code, and Kiln's tests run it against a
> simulated store. Nobody has yet run the Test button and a retention pass
> on a real bucket with versioning and Object Lock
> ([#3089](https://github.com/The-Verscienta/kiln_cms/issues/3089)), and
> the policy and lifecycle documents below have not been applied to one.
> Try it on a scratch bucket before you rely on it.

The key in a destination lives on the server. With the policies above,
whoever takes over the server (ransomware, a stolen key) can delete the
off-site backups as well as the local ones. This setup gives the server a
key that can add backups and can't remove any. It has five parts.

It protects the backups you already have. It doesn't stop a server that
was taken over from writing bad backups from then on, so keep backups for
longer than it would take you to notice, and run the restore drill.

**1. Turn on versioning, and Object Lock if your store has it.**

Without versioning a no-delete key protects nothing: `s3:PutObject` alone
can overwrite a backup with an empty file. With versioning, an overwrite
adds a version and the old one stays.

Object Lock goes further. It works only on a bucket with versioning, and
a locked version can't be deleted until its retention date, by this key or
any other:

- in **governance** mode, an account with `s3:BypassGovernanceRetention`
  can still delete it;
- in **compliance** mode nobody can, the account's root user included, and
  the period can't be shortened. You pay for the storage until then.

Set a default retention on the bucket, so every file Kiln uploads is locked
without Kiln asking for it. Start with governance mode and a short period,
on a scratch bucket: Object Lock can't be turned off once a bucket has it.

A locked copy also outlives an erasure. A backup holds the personal data
the site held when it was made
([What erasure does not reach](data-flows.md#what-erasure-does-not-reach)), and under compliance mode
nobody can remove it before the lock ends. Keep the lock no longer than
your backup retention.

**2. Give the server a key that can't delete.** Five permissions:

```json
{
  "Version": "2012-10-17",
  "Statement": [
    {
      "Sid": "KilnBackupsBucket",
      "Effect": "Allow",
      "Action": "s3:ListBucket",
      "Resource": "arn:aws:s3:::kiln-backups"
    },
    {
      "Sid": "KilnBackupsObjects",
      "Effect": "Allow",
      "Action": [
        "s3:PutObject",
        "s3:GetObject",
        "s3:AbortMultipartUpload",
        "s3:ListMultipartUploadParts"
      ],
      "Resource": "arn:aws:s3:::kiln-backups/kiln/site/*"
    }
  ]
}
```

It has no `s3:DeleteObject`, no `s3:DeleteObjectVersion` and no
`s3:ListBucketVersions`. It must also hold nothing that changes the
bucket's own rules: not `s3:PutLifecycleConfiguration`,
`s3:PutBucketVersioning`, `s3:PutBucketObjectLockConfiguration`,
`s3:PutObjectRetention`, `s3:PutObjectLegalHold` or
`s3:BypassGovernanceRetention`. A key that can rewrite the lifecycle rule
can expire every backup tomorrow.

**3. Keep the credentials that manage the bucket off the server.** Create
the bucket, its lifecycle rule and its lock with another identity, protected
by multi-factor sign-in, that is never stored on the Kiln host or in its
environment. Use the server's key for nothing else.

To restore, use a third, read-only key, also kept off the server:
`s3:GetObject`, `s3:GetObjectVersion`, `s3:ListBucket` and
`s3:ListBucketVersions`.

If you also send backups with `BACKUP_RCLONE_REMOTE`, rclone has a key of
its own in its configuration. Give that key the same limits, or the
server still holds a key that deletes.

**4. Let the bucket do the retention.** Untick **Delete its old backups
(retention)** on the destination and add a lifecycle rule
([how](#set-a-lifecycle-rule-for-unfinished-uploads)):

```json
{
  "Rules": [
    {
      "ID": "expire-old-backups",
      "Status": "Enabled",
      "Filter": { "Prefix": "kiln/site/" },
      "Expiration": { "Days": 35 },
      "NoncurrentVersionExpiration": { "NoncurrentDays": 30 },
      "AbortIncompleteMultipartUpload": { "DaysAfterInitiation": 7 }
    },
    {
      "ID": "remove-expired-delete-markers",
      "Status": "Enabled",
      "Filter": { "Prefix": "kiln/site/" },
      "Expiration": { "ExpiredObjectDeleteMarker": true }
    }
  ]
}
```

This is the bucket's whole lifecycle configuration, with the rule for
unfinished uploads in it: `put-bucket-lifecycle-configuration` replaces
every rule the bucket had.

A file leaves the listing 35 days after it was uploaded and is deleted 30
days after that. The marker rule is a rule of its own because AWS doesn't
allow `Days` and `ExpiredObjectDeleteMarker` in one rule. A lifecycle rule
can't delete a version that is still locked; it goes once the lock has
ended.

**5. Keep one copy the server can't reach at all, and restore from it.**
Replicate the bucket to another account, or pull it from another machine
with a read-only key, or keep an offline disk. Then run the
[restore drill](#restore-drill-quarterly) from that copy, on a machine
that is not the Kiln server. If backups are
[encrypted to a public recipient](#encrypting-backups), the drill also
shows you still hold the key.

**After a mass delete.** With a no-delete key, a delete only adds delete
markers and an overwrite only adds versions; the backups are still there
as older versions. With the read-only key, list the versions
(`aws s3api list-object-versions --bucket kiln-backups --prefix kiln/site/db/`),
download the version you want by its id
(`aws s3api get-object --version-id <id> …`) together with its `.sha256`
file, and restore from those. Do this before the lifecycle rule's
`NoncurrentDays` runs out.

**What you give up.** A lifecycle rule goes by age alone. It knows nothing
of what Kiln's own retention keeps:

- **The newest good backup.** Kiln never prunes the newest verified backup
  of each component. A lifecycle rule does: if backups stop for longer than
  its `Days`, it deletes the last one you have. Choose a period well beyond
  the longest gap you would notice, and
  [alert on a missed backup](#check-that-each-destination-is-still-reached).
- **Recovery points, schedule keep rules and holds.** A `.keep` marker, a
  schedule's keep setting and a hold before an editor operation keep a
  backup in `BACKUP_DIR` and on destinations Kiln prunes. The lifecycle rule
  deletes it at its age all the same.
- **History.** Kiln isn't told what the rule deleted. The History row still
  shows the destination's chip as "ok" for a backup that has left the
  bucket.

What to expect from Kiln with this key:

- **Backups and re-sends** work as before.
- **Test** passes, and can't delete its probe: each Test leaves one
  `kiln-test-<random>.txt` under `<prefix>/.kiln-test/` until the lifecycle
  rule removes it.
- **Retention left ticked** fails nothing. Each pass logs "left N old
  backup(s) the store would not delete … The key may not delete there
  (s3:DeleteObject)" and deletes nothing
  ([When the store keeps a backup](#when-the-store-keeps-a-backup)).
- **Object Lock with a key that may delete** (the
  [version-pruning policy](#let-kiln-remove-old-versions) on a locked
  bucket) is the middle way: Kiln's keep rules decide, and the lock sets
  the earliest moment a backup can go. Until then each pass logs the locked
  backups as kept.

**Other providers.** The steps above are AWS's. The table is from each
provider's documentation, and none of it has been tried with Kiln:

| Store | What its documentation says |
|---|---|
| Backblaze B2 | Has Object Lock, in governance and compliance mode; it can't be turned off. Deleting a file by name needs only the `writeFiles` capability, and deleting a version needs `deleteFiles`. Make an application key without `deleteFiles`; check the capabilities of a key made in the console, which may include it. |
| Cloudflare R2 | Has no versioning and no S3 Object Lock, so steps 1 and 4 don't apply. Use R2's own bucket locks instead: they refuse deletes and overwrites, and take precedence over lifecycle rules. Anyone who can edit the bucket's settings can remove a lock, so give Kiln a token with **Object Read & Write** only. Keep the lock no longer than Kiln's retention, or untick retention. How Kiln's retention reads R2's refusal has not been checked. |
| Wasabi, MinIO, Garage | Not checked. Read their documentation for versioning, object lock, lifecycle rules, and which permission deletes a version. |

<a id="what-can-go-wrong-with-an-s3-destination"></a>

#### What can go wrong with an S3 destination

When saving:

| Message | Meaning |
|---|---|
| "the endpoint must use https:// (http:// only for a host in BACKUP_S3_PRIVATE_HOSTS)" | An `http://` endpoint whose host isn't listed. Use `https://`, or list the host ([above](#reach-a-store-on-your-own-network)). |
| "the endpoint resolves to a private or loopback address; list its host in BACKUP_S3_PRIVATE_HOSTS to allow it" | A store on your network. List the name Kiln connects to. |
| "the endpoint must not be a .local or .internal host unless BACKUP_S3_PRIVATE_HOSTS lists it", "the endpoint must not be a loopback host" | As it says. |
| "the endpoint resolves to a link-local or metadata address, which no setting allows", "the endpoint must not be a metadata host" | No listing allows these. |
| "kiln-backups.minio.lan: hostname could not be resolved" | The name Kiln connects to doesn't resolve on this node. Without **Path style** that is `<bucket>.<host>`: tick **Path style**, or fix DNS. A host with only IPv6 addresses reads this way too. |
| "the endpoint must not have a path", "the endpoint must be a bare URL", "the endpoint must not contain credentials" | Enter the scheme, host and port only. The bucket goes in **Bucket**, the folder in **Prefix**, the keys in their own fields. |
| "the bucket name must be 3 to 63 lowercase letters, digits, dots and hyphens, …" and the other bucket-name messages | The name breaks S3's naming rules. |
| "the region must be lowercase letters, digits and hyphens, e.g. us-east-1 or auto" | As it says. |
| "the prefix must be folder names of letters, digits, dots, hyphens and underscores, separated by /" | No spaces or other characters, no `.` or `..` folder. |
| "the access key id must not contain spaces" | Usually a paste with a space in it. |
| "the endpoint names a bucket (kiln-backups): use the service endpoint (https://s3.us-east-1.amazonaws.com) and put the bucket in the bucket field" | The endpoint is a bucket's own address on a known store. Enter the endpoint it names, and the bucket in **Bucket** ([Settings for each provider](#settings-for-each-provider)). |
| "this is, contains or is inside another destination; choose a place of its own" | Another S3 destination has this bucket on this endpoint with a prefix inside or around this one, or writes there through an endpoint that names the bucket ([Retention on an S3 bucket](#retention-on-an-s3-bucket)). |

On a Test or a backup (on a Test, after the step: "checking the bucket: …"):

| Error | What to do |
|---|---|
| "the store refused access (AccessDenied); check the key's permissions", "the store refused to read the file (AccessDenied); …" | The key lacks a permission ([above](#give-the-key-only-what-it-needs)), often `s3:ListBucket`, or the bucket's own policy refuses it. |
| "the store doesn't know the access key id (InvalidAccessKeyId)", "the store refused the secret access key (SignatureDoesNotMatch)" | Re-enter both keys on **Edit**. |
| "the bucket does not exist (NoSuchBucket)", "the bucket does not exist" | Check **Bucket** and the endpoint (an R2 bucket is under its account's endpoint). On a destination saved before #3141 whose endpoint names a bucket (`https://kiln.s3.amazonaws.com`, **Bucket** `site`), the Test never checks the bucket in **Bucket**: with **Path style** unticked it checks the bucket `site.kiln`, and ticked it asks the bucket `kiln` for an object named `site`, whose absence reads as the bucket missing. Its **Edit** form says "This endpoint names a bucket": move it to the service endpoint ([below](#move-a-destination-off-an-endpoint-that-names-its-bucket)). |
| "the bucket is in the region eu-west-1; set the region (and endpoint) to match", "the bucket is in another region or behind another endpoint; …", "the store refused the request's region (AuthorizationHeaderMalformed); check the region" | The region, or the endpoint, is not the bucket's. |
| "this server's clock is more than 5 minutes off the store's (RequestTimeTooSkewed); fix the clock (NTP)" | Fix the server's clock; no retry helps. |
| "the endpoint answered with a redirect (HTTP 302); check the endpoint" | The endpoint is not the store's S3 API (a web console's address, say). Kiln never follows a redirect. |
| "the store refused a part of the upload (InvalidPart)", "the file is larger than the store accepts (EntityTooLarge)" | The store refused the upload for good; that upload is aborted. The next backup starts the file over. |
| "the store failed the request (HTTP 500, InternalError)", "the store asked to slow down (SlowDown)", "couldn't reach the store (timeout)", "the store refused the request (HTTP 400)" | Retried six times; this is the last answer. The next attempt of the step tries again, continuing the upload. |
| "the store's answer was larger than the 8388608 bytes expected; it was cut off" | The store sent far more than an S3 answer holds. Check the endpoint. |
| "kiln-media-20261117-031700.part01.tar.gz is larger than the 5 TiB an S3 object can hold" | S3 holds no larger object, so this file can't go to an S3 destination; nothing was sent. |
| "the file read back doesn't match its sha256; it was not kept" | A read from the store didn't match the object's `x-amz-meta-kiln-sha256`. |
| "… timed out after 30 s" (a Test) | The store didn't answer in time, or its retries ran past the Test's 30 seconds. |

<a id="move-a-destination-off-an-endpoint-that-names-its-bucket"></a>

#### Move a destination off an endpoint that names its bucket

A destination saved before #3141 may have a bucket's own address as its
endpoint, for example `https://kiln.s3.amazonaws.com`; its **Edit** form
says "This endpoint names a bucket" under **Endpoint**. It keeps working,
but its row may read **Not pruned:** "it overlaps another destination"
([Retention on an S3 bucket](#retention-on-an-s3-bucket)), and a new
destination with such an endpoint is refused. To give it the store's
service endpoint, as a platform admin:

1. Open **Backups** (`/editor/backups`), choose the **Destinations** tab and
   click **Edit** on the destination. Write down its **Name**,
   **Endpoint**, **Region**, **Bucket**, **Prefix**, whether **Path
   style** is ticked, and whether **Delete its old backups (retention)**
   is. You'll need its access key and secret too: they are never shown
   again, so have them from your store. Click **Cancel**. The location
   fields can't be edited, which is why this takes a delete.
2. Work out where it writes now. Split the endpoint's host into the bucket
   in front and the service host behind it: `kiln` and `s3.amazonaws.com`.
   With the **Bucket** `site` and the **Prefix** `a`:

   | Path style | Where its backups are | The new destination's Endpoint, Bucket, Prefix |
   |---|---|---|
   | ticked | the bucket `kiln`, under `site/a/` | `https://s3.amazonaws.com`, `kiln`, `site/a` |
   | unticked | the bucket `site.kiln`, under `a/` | `https://s3.amazonaws.com`, `site.kiln`, `a` |

   For AWS you can use the bucket region's endpoint instead
   (`https://s3.eu-west-1.amazonaws.com`, [Settings for each provider](#settings-for-each-provider)).
   To start afresh somewhere else, choose any other bucket or prefix.
3. Click **Delete** on the row. Kiln asks "Delete the destination
   Offsite S3? Backups stop being sent to it; the files already there stay,
   and are no longer pruned." Click **Delete destination**, and the page says "Destination
   deleted." Delete it, don't only disable it: a disabled destination's
   files are still there, so a new one at the same place would still be refused.
4. Click **Add a destination**, pick **S3-compatible storage**, and enter
   the settings from step 2, the same region and **Path style**, the
   keys, and the name it had if you like (a deleted destination's name is
   free again). Click **Save destination**. The page says "Destination
   added." and the row reads, for the first line of the table,
   `s3://kiln/site/a (s3.amazonaws.com)`.
5. Click **Test** on the row and wait for "Offsite S3: the test passed (on
   kiln@node1).". The next backup is sent there.

**The backups the old destination sent stay in the bucket, and nothing
prunes them.** Retention deletes only what a destination itself sent
([Retention on a destination](#retention-on-a-destination)), and the new
destination is another one, even at the same place. Delete them by hand,
or with a lifecycle rule on their prefix, once newer backups have reached
the new destination.

What can go wrong:

| Message | Meaning |
|---|---|
| "this is, contains or is inside another destination; choose a place of its own" | The old destination is still there, perhaps disabled, or another destination writes at the same place. Delete it first. |
| "the endpoint names a bucket (kiln): use the service endpoint (https://s3.amazonaws.com) and put the bucket in the bucket field" | The endpoint still has the bucket in front of the host. Enter the service endpoint it names. |

### Back up to an SFTP server

A destination of the kind **SFTP server** sends each in-app backup to a
folder on any host that speaks SFTP: a NAS, a storage box, a server running
OpenSSH (#2222). Kiln uses Erlang's own SSH client, so nothing extra goes
in the image. Large files resume where they stopped
([Resumable uploads](#resumable-uploads)). There is no plain FTP: it sends
the password in the clear.

**Before you start:**

- a running release with the `add_backup_destination_host_key` migration
  applied, and a platform admin account;
- an account on the server that may write to the backup folder, with a
  password, a private key, or both;
- the server's host key fingerprint, to compare with what Kiln reads. On
  the server, run `ssh-keygen -lf /etc/ssh/ssh_host_ed25519_key.pub` (or
  the `.pub` of the key type the server uses). It prints
  `256 SHA256:… root@host (ED25519)`. The server needs an Ed25519, ECDSA or RSA
  key. Kiln can't use OpenSSH's post-quantum host keys (`ssh-mldsa44-ed25519`)
  yet, so if you add one, keep the older key beside it.

**Steps:**

1. On **Backups → Destinations**, choose **Add a destination**, then
   **SFTP server**.
2. Fill in **Host** (a name or an IP address, nothing else), **Port** (22
   when blank), **Username** and **Path**, an absolute folder such as
   `/backups/kiln` or `/volume1/Backup Share/kiln`. Kiln keeps files in
   `<path>/db` and `<path>/media` and creates the folders it needs. A folder
   name may hold letters and digits of any script, spaces and `. _ - + @ ,`
   (#3199, #3426), since NAS share names often have a space or an accent
   (`/volume1/Sauvegardes Société`); see
   [What a path may hold](#what-an-sftp-path-may-hold).
3. Enter a **Password**, a **Private key**, or both. A private key is the
   whole file, `-----BEGIN … PRIVATE KEY-----` included: OpenSSH or PEM,
   Ed25519, ECDSA or RSA of 2048 bits or more, **without a passphrase**
   (remove one with `ssh-keygen -p -N "" -f <key file>`; Kiln stores the key
   encrypted). Both are stored encrypted and never shown again.
4. Save. The destination is saved **disabled**: Kiln sends nothing to a
   server until you confirm its host key.
5. On the destination's row, choose **Check host key**. Kiln connects,
   reads the key the server signs with, and disconnects before logging in,
   so no password or key is sent. Compare the fingerprint it shows with
   the one `ssh-keygen -lf` printed on the server. If they match, choose
   **Trust this key**.
   Or paste the fingerprint you expect into **Or the fingerprint you
   expect** and choose **Look for it**: Kiln asks the server for a key of
   each type it trusts and stops at the one with that fingerprint. "The
   server presented no key with that fingerprint" means none matched, and
   nothing was trusted.
6. Choose **Enable**, then **Test**. Test logs in, creates the path where
   it is missing, writes a file under `<path>/.kiln-test/`, reads it back
   and deletes it.

The trusted key is shown on the row ("Trusted ssh-ed25519 key SHA256:…,
since …") and recorded in the instance security log as **Backup server host
key trusted**, with the key it replaced. Only a platform admin can check or
trust a key; see [ADR 0079](decisions/0079-an-sftp-destinations-host-key-is-trusted-once-by-a-platform-admin-and-a-changed-key-fails-the-destination.md).

<a id="when-the-servers-host-key-changes"></a>

#### When the server's host key changes

Every connection checks the server's key before logging in, and offers only
the trusted key's type. If the server presents another key, the destination
fails for good with "the server's host key changed (offered SHA256:…,
trusted SHA256:…); if the change is expected, a platform admin checks and
trusts the new key", nothing is sent, and:

- the instance security log records **Backup server host key changed**,
  with both fingerprints;
- every platform admin gets the security alert "A backup server's host key
  changed", by bell and email.

Both happen at most once an hour per destination, however often a backup
retries. Each destination has its own alert window (#3201), so when two
servers' keys change within minutes of each other, the admins get one alert
naming each. A key that changed can mean someone is between Kiln and the
server.

Every refused connection, not only the hourly one, is also recorded on the
destination (#3427). That is what stops two SFTP destinations proven to be
different servers from pruning
([Let two SFTP destinations on different servers both prune](#let-two-sftp-destinations-on-different-servers-both-prune)).
If that write fails (the database didn't answer), the log says "Backups: an
SFTP host key refusal was not stamped (…)", and the server that met the
refusal remembers it (#3767). Before it next prunes an SFTP destination, it
records the refusal with the time it happened; while it can't, it prunes no
SFTP destination and says "couldn't record that an SFTP server was refused
for another host key". Only that one server remembers it, and only until it
restarts: on a cluster another node may still prune the pair, and after a
restart so may this one, until that destination is contacted or tested
again, or a key is trusted on either row.

Find out why before trusting the new one: a reinstalled server or a
regenerated key is routine, an unexplained change is not. When you know it
is expected, choose **Check again** on the row, compare, and trust the new
key.

A server that no longer offers its trusted key's type at all fails with
"the server no longer offers its trusted … host key, or no algorithm Kiln
accepts …" and raises no alert. Check and trust its key again; if the check
fails the same way, the server is too old to share an algorithm with Kiln,
which refuses SHA-1.

<a id="what-an-sftp-path-may-hold"></a>

#### What a path may hold

**Path** is a list of folder names separated by `/`, and must start with
`/`. Each folder name may hold letters and digits of any script (`é`, `ß`,
`Ж`, `备份`), the space, and `.` `_` `-` `+` `@` `,` (#3199, #3426). Kiln
sends the path to the server as one length-prefixed UTF-8 string, never
through a shell, so only the characters that separate folders or climb out
of them could do harm, and those are what it still refuses:

- `.` or `..` as a folder name;
- `~`, `\`, a NUL or any control character;
- a space at the start or end of a folder name (`/backups /kiln`): the
  name would not read back the way it was typed. Spaces at the ends of the
  whole path are trimmed when it is saved.

It also refuses characters that would make one name look like another:

- combining marks, the accents and vowel signs written as a separate
  character after a letter. Most accented Latin, Greek and Cyrillic letters
  have a single-character form and are fine, but a word that needs a mark
  (most Devanagari and Thai words, `हिंदी`) can't be written yet;
- any space but the ordinary one (a no-break space, an ideographic space,
  a line separator);
- invisible format characters: right-to-left overrides, zero-width joiners.

Each folder name may be at most 255 bytes and the whole path 512 bytes. A
letter outside ASCII takes two to four bytes, so a name of accented or CJK
letters holds fewer characters.

**One spelling per name.** The same accented letter can be stored as one
character (composed, NFC) or as a letter followed by a mark (decomposed,
NFD); macOS often hands over the second when you paste a folder name.
Kiln stores the path in NFC when you save, whichever form you typed, so
`/Société` typed either way is one location: a second destination on the
same host, port and login with the other spelling is refused as inside the
first. A character that has a plain equivalent, such as U+212B ANGSTROM
SIGN, is saved as that letter (`Å`).

**A folder the server already has in another spelling.** Some file systems
compare names byte for byte, so a folder made on a Mac or by NAS software
in NFD is, to them, a different folder from the NFC name Kiln stores. Before
each backup, Test, listing or delete, Kiln looks for each folder of the path
that has a letter outside ASCII:

- if the server has it exactly as stored, Kiln uses it;
- otherwise, if the parent folder holds exactly one entry that reads the
  same in NFC, Kiln uses that entry under its own spelling and creates no
  twin beside it;
- if it holds two or more such entries, every call fails with "two folders
  on the server named … differ only in Unicode composition; rename one of
  them". Rename or remove one on the server;
- if it holds none, Kiln creates the folder as stored.

If the server doesn't have it as stored and the account can't list the
parent folder (a NAS volume root often can't be), Kiln can't see whether
another spelling is there. It then creates nothing, and every call fails with
"the server has no folder … spelled as Kiln stores it, and the account can't
list the folder it belongs in, …" (#3766). Let the account list the parent
folder. If you are sure no folder of that name is there in either form,
you can create it instead, from a system that keeps the name in NFC (a
folder made on a Mac may be in NFD, and Kiln still won't find it). A folder
the server has exactly as stored needs no listing, and neither does a path
of plain ASCII letters.

An S3 destination's **Prefix** is not widened: it still takes only ASCII
letters, digits, dots, hyphens and underscores.

<a id="reach-an-sftp-server-on-your-own-network"></a>

#### Reach an SFTP server on your own network

As for S3 ([above](#reach-a-store-on-your-own-network)), the host must
resolve only to public addresses unless the operator lists it, here in
`BACKUP_SFTP_PRIVATE_HOSTS`, on every node:

```bash
BACKUP_SFTP_PRIVATE_HOSTS=nas.lan,10.0.0.5
```

The list is SFTP's own: a host listed in `BACKUP_S3_PRIVATE_HOSTS` or
`BACKUP_WEBDAV_PRIVATE_HOSTS` is not open to SFTP. Exact names or IP addresses only, and no listing opens a
link-local or metadata address. The host is resolved when the destination
is saved and again before every connection, which goes to the address
checked.

#### How an upload to an SFTP server works

Each file goes up under a temporary name, `<name>.<token>.partial`, in
pieces of at most 128 KiB, and is renamed into place once its size matches.
A server that supports `posix-rename@openssh.com` (OpenSSH) replaces the
old file in one step; on one that doesn't, Kiln deletes the old file first.
An interrupted upload continues from where the server's copy ends, after
reading back its last MiB and comparing it with the file here; a copy that
doesn't match starts over. A file already there with the same size and
sha256 is not sent again.

What lands is checked by its size, and on a resume by that read-back, not by
reading the whole file back over the network. A server that crashes right
after the rename can leave a short file; the next backup checks a file of
the right size in full before skipping it.

Kiln refuses symbolic links where its own files and folders go (`db`,
`media`, a backup file, a `.partial`), and never follows them. Your
**Path** itself may run through a link, as NAS shares often do.

<a id="retention-on-an-sftp-server"></a>

#### Retention on an SFTP server

As on any destination ([Retention on a destination](#retention-on-a-destination)),
with these limits:

- **Not while `BACKUP_RCLONE_REMOTE` is set**, which can name the same
  server under any name. The row shows **Not pruned:** "it can't be
  compared with BACKUP_RCLONE_REMOTE", and each pass logs "can't confirm it
  doesn't overlap BACKUP_RCLONE_REMOTE". The env remote is not pruned while
  any SFTP destination exists, enabled or not: with
  `BACKUP_RCLONE_REMOTE_PRUNE` on, its row says "… nothing is pruned here:
  an SFTP destination can't be compared with it".
- **A path with accented or other non-ASCII folder names is looked up once
  per pass** (#3765). Kiln asks the server how it spells each such folder
  ([Unicode letters in the path](#back-up-to-an-sftp-server)) when the pass
  lists the destination, and deletes under that spelling. If a folder is
  renamed while a pass runs, the next delete finds the base gone, looks the
  path up once more and carries on there. A file whose folder is gone is
  never counted as deleted: the pass stops with "the db folder is no longer
  on the server …".
- **Two SFTP destinations overlap** when they have the same host, port and
  username and one path is inside the other. Such a destination can't be
  saved.
- **Another SFTP path inside or around this one blocks retention on both**,
  whatever its host, port or username: one server answers to many names and
  logins. The paths are compared without regard to case (#3426), since many
  NAS shares and macOS servers treat `/Backups` and `/backups` as one
  folder. The row shows **Not pruned:** "another SFTP destination uses a
  folder inside or around this one's; the app can't tell whether it is the
  same server until both trust host keys of the same type that differ, and
  each has passed a Test of its trusted key since the later of the two was
  trusted, and since either last refused a contact".
- **Two servers Kiln can tell apart both prune** (#3200). A pair whose
  paths nest is treated as two servers, and neither blocks the other, only
  when all of these hold:
  - both rows trust a host key, and of the same type (both `ssh-ed25519`,
    say);
  - the two fingerprints differ;
  - each row's last **Test** passed under the key the row trusts now, and
    began after the later of the two "since" times on the rows' trusted
    keys (#3427);
  - and began after the last time Kiln refused to connect to either row's
    server because it offered another key (#3427).

  A Test connects only to a server that offers the row's trusted key, so a
  passed Test shows the key is still that server's own after both keys were
  in place. Any other pair stays blocked: a row with no trusted key yet,
  keys of different types (one server has an ed25519 key and an RSA key),
  one fingerprint on both (one server by name and by IP address), a row
  whose last Test failed, or one not tested since the other key was
  trusted. The last covers a server reinstalled with a new key while its
  row was disabled: until it is tested again it could still be the other
  server. The exact overlap above (same host, port and username, compared
  exactly) is never lifted.

<a id="let-two-sftp-destinations-on-different-servers-both-prune"></a>

##### Let two SFTP destinations on different servers both prune

**Before you start:** two SFTP destinations on different servers, with
paths inside or around each other (both `/backups`, say), **Delete its old
backups (retention)** ticked on both, each row showing **Not pruned:** with
the message above. You need to be a platform admin, as for everything on
the Destinations tab.

When only the Tests are missing, each row also says **Press Test on both
destinations to let them prune.** under its badge, with a link here. A row
that a Test can't clear (no trusted key, keys of different types, one
fingerprint) shows no such line.

1. On **Backups → Destinations**, read the trusted key on each row:
   "Trusted ssh-ed25519 key SHA256:…, since …". The two must name the same
   type and different fingerprints.
2. If the types differ, trust a key of one type on both. On the row whose
   type is the odd one out, run `ssh-keygen -lf` on that server for the
   `.pub` of the other row's type (`/etc/ssh/ssh_host_ed25519_key.pub`),
   paste the fingerprint into **Or the fingerprint you expect** and choose
   **Look for it**, then **Trust this key**. The row's "since" time moves
   to now.
3. Choose **Test** on the first row. When it finishes, the row reads "Last
   test passed … on …".
4. Choose **Test** on the second row.

Once both Tests pass, both rows show **Prunes its old backups**, and the
next backup to each prunes it. Order doesn't matter, as long as both Tests
start after the last trust: trusting a key again on either row (step 2, or
after a key change) blocks the pair until both are tested again. A Test
counts from when you pressed it, and only for the key it connected under,
so one still running when the other row's key was trusted doesn't count:
press **Test** again once it finishes.

**When a server's key changes after both rows are proven.** Any contact
with the server, a backup, a retention pass or a Test, that is refused
because the server offers another key records the refusal on that row
(#3427), as well as failing the destination
([When the server's host key changes](#when-the-servers-host-key-changes)).
From then on the pair is blocked again, and both rows show **Press Test on
both destinations to let them prune.** Find out why the key changed, trust
the new key if it is expected, then press **Test** on both rows. A
refusal recorded before the row's key was trusted again doesn't count
against the new key. A refusal that couldn't be recorded still blocks the
pair on the server that met it
([When the server's host key changes](#when-the-servers-host-key-changes)).

**What it doesn't see:**

- **A key that changes on a server nothing contacts.** A disabled row never
  connects, so its server's new key isn't seen, and the pair stays proven,
  until someone presses **Test** on it or trusts a key on either row.
- **Clocks that disagree between nodes.** On a cluster, the Test's start,
  the trust time and a refusal are each stamped by the clock of the node
  that did it. A node whose clock is behind can stamp a refusal earlier
  than a Test that really came before it, and the pair then counts as
  proven. Keep the nodes' clocks in sync (NTP).
- **Two servers with different keys over one disk:** two SSH daemons in
  front of one share, or a high-availability pair with a key per node.
  Kiln sees two servers. Untick retention on one of them.
- **Anything but SFTP.** An SFTP destination still can't be compared with
  an S3, rclone or directory destination, or with `BACKUP_RCLONE_REMOTE`.

Whatever slips through, retention only ever deletes what this
installation's own backup directory sent to that destination
([Retention on a destination](#retention-on-a-destination),
[ADR 0064](decisions/0064-retention-on-a-backup-destination-deletes-only-what-this-installation-sent-there.md)):
two rows on one folder would prune each other's copies of this
installation's backups sooner than either schedule asks, not another
installation's.

<a id="what-can-go-wrong-with-an-sftp-destination"></a>

#### What can go wrong with an SFTP destination

When saving:

| Message | Meaning |
|---|---|
| "an SFTP destination stays disabled until its host key is confirmed" | Save it disabled, then check and trust its key on the row. |
| "the host resolves to a private or loopback address; list its host in BACKUP_SFTP_PRIVATE_HOSTS to allow it" | A server on your network. Have the operator list it ([above](#reach-an-sftp-server-on-your-own-network)). |
| "the host must not be a .local or .internal host unless BACKUP_SFTP_PRIVATE_HOSTS lists it", "the host must not be a loopback host" | As it says. |
| "the host resolves to a link-local or metadata address, which no setting allows", "the host must not be a metadata host" | No listing allows these. |
| "the host must be a host name or an IP address, with no scheme or port" | Enter `nas.example.com`, not `sftp://nas.example.com:22`; the port has its own field. |
| "the path must be absolute, e.g. /backups/kiln" | A path relative to the login folder could be the same folder as an absolute one, which Kiln couldn't tell. |
| "the path must be folder names of letters, digits, spaces and . _ - + @ , separated by /" | No other characters (no `~`, `\`, combining mark, space other than the ordinary one, or invisible format character), no `.` or `..` folder, and no folder name over 255 bytes ([What a path may hold](#what-an-sftp-path-may-hold)). |
| "the path must be text", "the path must be written in composed (NFC) form" | The first: the path isn't valid UTF-8, which only a release console can send. The second: a path that never went through a save, which puts it in NFC. Type the path again on **Edit** and save. |
| "the path must not have a space at the start or end of a folder name" | Remove the space next to the `/`: `/backups /kiln` is refused, `/backups/my kiln` is not. |
| "the path is too long" | The path is over 512 bytes. |
| "enter a password, a private key, or both" | As it says. |
| "the private key has a passphrase; remove it with ssh-keygen -p -N \"\" -f <key file> (the key is stored encrypted)" | Erlang's SSH client can't open an encrypted OpenSSH key. |
| "the private key couldn't be read; paste an OpenSSH or PEM private key", "DSA keys are not supported; …", "the RSA key is shorter than 2048 bits; …" | Paste the private key file whole, of a supported type. |
| "this is, contains or is inside another destination; choose a place of its own" | Another SFTP destination on this host, port and login has a path inside or around this one, the same letters in either Unicode composition counting as one ([One spelling per name](#what-an-sftp-path-may-hold)). |

On **Check host key**, a Test or a backup:

| Error | What to do |
|---|---|
| "confirm the server's host key first: …" | Check and trust the server's key on the row. |
| "the server's host key changed (offered …, trusted …); …" | See [When the server's host key changes](#when-the-servers-host-key-changes). |
| "the server no longer offers its trusted … host key, or no algorithm Kiln accepts (Kiln refuses SHA-1); …" | Check and trust its key again. If that fails too, update the server's SSH configuration. |
| "the server refused the username and credentials" | Check the username and re-enter the password or key on **Edit**. The server's own message is never shown. |
| "the server offers no host key or algorithm Kiln accepts (Kiln refuses SHA-1)" (on **Check host key**) | A very old server, or a server with only host key types Kiln doesn't trust (DSA, or a post-quantum one such as `ssh-mldsa44-ed25519`). Update its SSH configuration, or give it an Ed25519 host key as well. |
| "couldn't connect to the server (connection refused)", "(timed out)", "(unreachable)" | Retried three times within the step; check the host, the port and the firewall. |
| "the server didn't open an SFTP session (is the SFTP subsystem on?)" | Enable the `sftp` subsystem in the server's `sshd_config`. |
| "…: permission denied on the server", "…: the server is out of space or over its quota", "creating the path: the server refused (SFTP failure)" | The account can't write there, or the disk is full. These fail the destination at once. |
| "db on the server is a symbolic link; Kiln doesn't follow links there" | Replace the link with a real folder, or point **Path** at the folder the link names. |
| "two folders on the server named … differ only in Unicode composition; rename one of them" | The server has two spellings of a folder in **Path** and neither is the one Kiln stores, so it can't tell which you mean. Rename or remove one on the server ([What a path may hold](#what-an-sftp-path-may-hold)). |
| "the server has no folder … spelled as Kiln stores it, and the account can't list the folder it belongs in, …" | A folder in **Path** with a letter outside ASCII may be there in another Unicode form, unseen. Let the account list its parent folder; create the folder only if there is none ([What a path may hold](#what-an-sftp-path-may-hold)). |

### Back up to a WebDAV server

A destination of the kind **WebDAV server** sends each in-app backup to a
folder on a server that speaks WebDAV over HTTPS: Nextcloud or ownCloud, a
NAS's WebDAV service, Apache with `mod_dav`, or nginx with
`nginx-dav-ext-module` (part of #2222). Kiln sends the requests itself, so
nothing extra goes in the image. Each file is sent whole: an upload that is
cut off starts over on the next try instead of resuming.

**Before you start:**

- a running release and a platform admin account. There is no migration to
  apply;
- the folder's `https://` URL. Plain `http://` is never accepted, since
  Basic auth would send the password in the clear. The server's certificate
  must verify against the CA certificates of the operating system Kiln runs
  on, for the host name in the URL: a self-signed certificate can't be used
  yet;
- an account on the server that may create folders in that folder and
  write, read, rename and delete files there, and its password. On a
  Nextcloud with two-factor sign-in, an app password
  ([Nextcloud and ownCloud](#nextcloud-and-owncloud));
- for a server on your own network, its host name in
  `BACKUP_WEBDAV_PRIVATE_HOSTS` on every node
  ([Reach a WebDAV server on your own network](#reach-a-webdav-server-on-your-own-network)).

**Steps:**

1. Open **Backups** (`/editor/backups`), click the **Destinations** tab, then
   **Add a destination**.
2. Under **What kind of destination?** pick **WebDAV server**. Under the
   form you see "https:// only. A server with a self-signed certificate
   can't be used yet. Each upload is sent whole; an interrupted one starts
   over."
3. Fill in the form:

   | Field | What it takes |
   |---|---|
   | **Name** | Required, unique, at most 80 characters, for example `Cloud`. |
   | **Folder URL** | The folder's `https://` URL, for example `https://cloud.example.com/remote.php/dav/files/alice/Backups` or `https://nas.example.com/backups/kiln`. Port 443 unless the URL names one. No user name or password, query (`?…`) or fragment (`#…`) in it. A path pasted with spaces or accented letters (`…/Sauvegardes Société`) is read as if it were percent-encoded, and its folder names follow the same rules as an SFTP path ([What a path may hold](#what-an-sftp-path-may-hold)). Kiln keeps files in `<url>/db` and `<url>/media`, and creates the folders it needs. |
   | **Username** | The account's login. No `:` and no control character. |
   | **Password** | The account's password, or an app password. Stored encrypted and never shown again; on **Edit**, leave it blank to keep the stored one. |
   | **Enabled**, **Delete its old backups (retention)** | As for every destination ([above](#send-backups-to-several-destinations)). |

4. Click **Save destination**. While it reads **Checking…**, Kiln checks the
   URL and looks its host up in DNS. It doesn't contact the server yet.
   Then "Destination added." appears, and the row shows where it writes,
   with the path decoded: `https://alice@cloud.example.com/remote.php/dav/files/alice/Backups`.
5. Click **Test** on the row. In at most 30 seconds it finds the folder (and
   makes it where it is missing), writes `kiln-test-<random>.txt` under
   `<url>/.kiln-test/`, reads it back, and deletes it (the delete is tried
   even when the read fails). "Cloud: the test passed (on kiln@node1)."
   means a backup can be sent there. A failure reads "Cloud: the test
   failed (on kiln@node1): …", with the step that failed and why, for
   example "the server refused the username and password (HTTP 401)"
   ([What can go wrong with a WebDAV destination](#what-can-go-wrong-with-a-webdav-destination)).
6. Click **Back up now** on the **Backups** tab. When it finishes, the
   History row has the chip "Cloud · ok", and the folder holds
   `db/kiln-db-<stamp>.dump` and its `.sha256`, and the media files under
   `media/`, laid out as in `BACKUP_DIR`.

**Folder URL** and **Username** can't be changed after saving: two accounts
on one server can see different folders at the same URL, so the account is
part of where a destination writes. To move a destination or switch
accounts, add a new one and delete the old. The password can be changed on
**Edit**.

<a id="nextcloud-and-owncloud"></a>

#### Nextcloud and ownCloud

The folder's URL is `https://<host>/remote.php/dav/files/<user>/<folder>`,
where `<user>` is the account's user id. Nextcloud's Files app shows the
start of it under **Files settings**, as **WebDAV**. For an account
`alice` keeping backups in her `Backups/kiln` folder:

| Field | Value |
|---|---|
| **Folder URL** | `https://cloud.example.com/remote.php/dav/files/alice/Backups/kiln` |
| **Username** | `alice` |
| **Password** | An app password |

- **Use an app password.** With two-factor sign-in on, the account's own
  password is refused over WebDAV, and Test fails with "the server refused
  the username and password (HTTP 401)". Create one under **Personal
  settings → Security → Devices & sessions**, and paste it into
  **Password**. An app password also leaves the account's own password out
  of Kiln.
- **The older URL works too.** `https://<host>/remote.php/webdav/<folder>`
  is the same folder as `/remote.php/dav/files/<user>/<folder>`. Kiln
  compares the two as one place, with the **Username** you entered as
  `<user>`, so the second of two such destinations is refused as inside the
  first. When the login isn't the user id (a login by email address), the
  two spellings aren't recognized as one: don't add both.
- **Deleted files still count against the quota.** A delete through WebDAV
  moves the file to Nextcloud's trash, and overwriting a file keeps the old
  one as a version. Both count toward the account's quota until Nextcloud
  expires them, so the space retention frees here comes back only later.
  An account near its quota then fails backups with "the server is out of
  space or the account is over its quota (HTTP 507)". Give the account room
  for a few more backups than you keep, or shorten how long the server
  keeps them (`trashbin_retention_obligation` and
  `versions_retention_obligation` in Nextcloud's `config.php`).

<a id="apache-and-nginx"></a>

#### Apache and nginx

- **nginx needs `nginx-dav-ext-module`.** nginx's own `dav_methods`
  handles `PUT`, `DELETE`, `MKCOL` and `MOVE`, but not `PROPFIND`, which
  Kiln uses to find folders and list files. Without the module
  (`dav_ext_methods PROPFIND OPTIONS;`), Test fails with "the URL doesn't
  answer WebDAV (HTTP 405 to PROPFIND); check the URL".
- **Apache behind a proxy that ends TLS.** Apache compares a `MOVE`'s
  `Destination` header, which Kiln sends as the `https://` URL, with its own
  scheme and port. When a proxy in front of it speaks plain HTTP to it, the
  two differ and Apache answers `502`. Kiln retries, then fails the file
  with "moving db/… into place: the server failed the rename; a proxy in
  front of it may be changing the scheme or port (HTTP 502)". Have the
  proxy, or Apache itself, rewrite the header to the scheme Apache sees
  (with `mod_headers`: `RequestHeader edit Destination ^https: http: early`),
  or serve TLS on Apache directly.

<a id="reach-a-webdav-server-on-your-own-network"></a>

#### Reach a WebDAV server on your own network

As for S3 ([above](#reach-a-store-on-your-own-network)), the host must
resolve only to public addresses unless the operator lists it, here in
`BACKUP_WEBDAV_PRIVATE_HOSTS`, on every node:

```bash
BACKUP_WEBDAV_PRIVATE_HOSTS=nas.lan,10.0.0.5
```

- **Its own list.** A host in `BACKUP_S3_PRIVATE_HOSTS` or
  `BACKUP_SFTP_PRIVATE_HOSTS` is not open to WebDAV, and listing a host here
  opens neither of those.
- **Exact names or IP addresses**, comma-separated, case-insensitive. An
  entry with a scheme, a port, a path or a `*` is ignored.
- **Still `https://` only.** Unlike S3's list, listing a host doesn't allow
  `http://`. The certificate must be valid for the name in the URL (for an
  IP address, the certificate must name that address) and issued by a CA
  the operating system trusts, so a NAS with a self-signed certificate
  can't be used yet. A certificate from your own CA works once that CA is
  in the system's trust store on every node.
- **Nothing opens** a link-local or cloud-metadata address, nor a metadata
  host name.

The host is resolved when the destination is saved and again before every
call, and each call connects to the address checked, with the host name
kept for the certificate check and the `Host` header. A redirect is never
followed.

<a id="how-an-upload-to-a-webdav-server-works"></a>

#### How an upload to a WebDAV server works

1. The folder is found or made. Kiln asks for each folder from the one it
   wants upward (`PROPFIND`) until one answers, then makes the missing ones
   (`MKCOL`) downward from there only, so it never asks to make a folder
   above the server's WebDAV root.
2. A temporary file a stopped node left there (`<name>.<tag>.partial`) is
   deleted once it is old enough; one whose age the server doesn't give is
   left alone.
3. A file already in place with the same size and sha256 is not sent again.
4. The file is sent whole with one `PUT` to `<name>.<tag>.partial`, with its
   size in `Content-Length` (many servers refuse a chunked upload).
5. The temporary file's size must match. Then it is moved into place
   (`MOVE` with `Overwrite: T`), so no listing ever sees half a file.

There is no resume: a retry, or the next backup, sends the whole file
again. What lands is checked by its size, not read back. A failure after
the upload began deletes the temporary file, best-effort.

<a id="retention-on-a-webdav-server"></a>

#### Retention on a WebDAV server

As on any destination ([Retention on a destination](#retention-on-a-destination)),
with these limits:

- **Not while `BACKUP_RCLONE_REMOTE` is set**, which can name the same
  server under any name. The row shows **Not pruned:** "it can't be
  compared with BACKUP_RCLONE_REMOTE". The env remote is not pruned while
  any WebDAV destination exists, enabled or not: with
  `BACKUP_RCLONE_REMOTE_PRUNE` on, its row says "… nothing is pruned here:
  a WebDAV destination can't be compared with it".
- **Two WebDAV destinations overlap** when they have the same host, port
  and username and one folder is inside the other. Such a destination can't
  be saved.
- **Another WebDAV folder inside or around this one blocks retention on
  both**, whatever its host, port or username: one server answers to many
  names, and one account's files can be shared into another's. The paths
  are compared without regard to case. The row shows **Not pruned:**
  "another WebDAV destination uses a folder inside or around this one's on
  another host, port or account; the app can't tell whether it is the same
  server. Give each a folder of its own." Unlike SFTP, no Test lifts it: a
  WebDAV server has nothing like a host key to tell it from another.
- **A destination at a server's root blocks all the others.** A **Folder
  URL** with no path (`https://nas.example.com/`) is around every other
  WebDAV folder, so no WebDAV destination prunes while it exists. Give
  every destination a folder of its own below the root.

<a id="what-can-go-wrong-with-a-webdav-destination"></a>

#### What can go wrong with a WebDAV destination

When saving:

| Message | Meaning |
|---|---|
| "the URL must use https:// (Basic auth over http:// would send the password in the clear)" | Use the server's `https://` address. No setting allows `http://`. |
| "the URL must be a folder's https:// URL, e.g. https://cloud.example.com/remote.php/dav/files/alice/Backups" | The URL couldn't be read, or isn't `https://`. |
| "the URL must not hold a username or password; use the fields for them", "the URL must not have a query (?…) or a fragment (#…)" | Remove them from the URL. |
| "the URL's host must be a host name or an IP address", "the URL's port must be a number from 1 to 65535" | As it says. |
| "the host resolves to a private or loopback address; list its host in BACKUP_WEBDAV_PRIVATE_HOSTS to allow it" | A server on your network. Have the operator list it ([above](#reach-a-webdav-server-on-your-own-network)). |
| "the host must not be a .local or .internal host unless BACKUP_WEBDAV_PRIVATE_HOSTS lists it", "the host must not be a loopback host" | As it says. |
| "the host resolves to a link-local or metadata address, which no setting allows", "the host must not be a metadata host" | No listing allows these. |
| "the URL's path must be folder names of letters, digits, spaces and . _ - + @ , separated by /", "the URL's path is too long" | As for an SFTP path ([What a path may hold](#what-an-sftp-path-may-hold)). |
| "the URL's path must not hold an encoded / or NUL", "the URL's path must be text", "the URL's path has a % that isn't followed by two hex digits" | A `%2F`, a `%00`, or a `%` sequence that isn't UTF-8 text. Type the folder names as they read. |
| "the URL's path must not have a space at the start or end of a folder name" | Remove the space (or `%20`) next to the `/`. |
| "the username is missing", "the username must not contain : or control characters", "the password is missing" | As it says. |
| "this is, contains or is inside another destination; choose a place of its own" | Another WebDAV destination with this host, port and username has a folder inside or around this one. |

On a Test or a backup:

| Error | What to do |
|---|---|
| "the server refused the username and password (HTTP 401)" | Check the username, and enter the password again on **Edit**. On Nextcloud with two-factor sign-in, use an app password. The server's own message is never shown. |
| "the server asks for an authentication other than Basic (HTTP 401); Kiln signs in with Basic auth only" | The server offers only Digest, NTLM, Negotiate or Bearer. Turn on Basic auth for the WebDAV share. |
| "the server refused access (HTTP 403); check the account's permissions on the folder" | The account can't read or write there. |
| "the URL doesn't answer WebDAV (HTTP 405 to PROPFIND); check the URL", "the URL doesn't answer WebDAV (HTTP 200 to PROPFIND, not 207); check the URL" | The URL is a web page or a server without WebDAV. On nginx, add `nginx-dav-ext-module` ([Apache and nginx](#apache-and-nginx)). |
| "no folder on the URL's path answers WebDAV, not even the server's root; check the URL" | Every folder from the URL up to the server's root answered "not found". The path is wrong, for example the user id in a Nextcloud URL. Nothing was made. |
| "the URL answered with a redirect (HTTP 301); check the URL" | Kiln never follows a redirect. Use the address the server redirects to. |
| "the server's certificate couldn't be verified (self-signed certificates aren't supported yet)" | The certificate is self-signed, from a CA the system doesn't trust, or for another name than the one in the URL. |
| "the server is out of space or the account is over its quota (HTTP 507)" | Free space or raise the quota. On Nextcloud, see the trash and versions note ([above](#nextcloud-and-owncloud)). |
| "the server refused the request as too large (HTTP 413); it may limit the size of an upload" | Raise the server's upload limit (nginx's `client_max_body_size`, Apache's `LimitRequestBody`, or the proxy's in front of it) above your largest backup file. A server that refuses before reading the upload and closes the connection may instead show as "couldn't reach the server (…)": Kiln retries and sends the whole file each time, until the step's time runs out. |
| "the server failed the rename; a proxy in front of it may be changing the scheme or port (HTTP 502)" | See [Apache and nginx](#apache-and-nginx). |
| "the server doesn't support WebDAV MOVE (HTTP 501)", or the same for another method | The server's WebDAV support is incomplete. |
| "the file is locked on the server (HTTP 423)", "the server failed the request (HTTP 503)", "couldn't reach the server (…)", "the server didn't answer in time" | Retried within the step; check the server and the network if they persist. |
| "two folders on the server named … differ only in Unicode composition; rename one of them" | As for SFTP ([What a path may hold](#what-an-sftp-path-may-hold)). |
| "the server has no folder … spelled as Kiln stores it, and the account can't list the folder it belongs in, …" | A folder on the URL's path has a letter outside ASCII, isn't there as Kiln stores it, and the server won't list its parent, so Kiln can't see whether it is there in another spelling. It makes nothing (#4040). Let the account list the parent folder; create the folder yourself only if you are sure there is none of that name ([What a path may hold](#what-an-sftp-path-may-hold)). |
| "the server's listing names other paths than the folder's" | The same check got a listing that isn't of the parent folder, often from a proxy that rewrites paths. Have the proxy pass WebDAV answers through with the paths Kiln asked for. |

### Manage destinations from a release console

The tab's code interfaces work from a release console too, with an actor
whose effective platform role is admin. This adds a Local destination
(`BACKUP_LOCAL_DESTINATION_ROOTS=/mnt/nas`) and tests it:

```bash
bin/kiln_cms rpc '
admin = KilnCMS.Accounts.get_user_by_email!("you@example.com", authorize?: false)

{:ok, d} =
  KilnCMS.Backups.create_backup_destination(
    %{name: "NAS", kind: "local", settings: %{"path" => "/mnt/nas/kiln"}},
    actor: admin
  )

{:ok, d} = KilnCMS.Backups.test_destination(d.id, actor: admin)
IO.inspect(Map.take(d, [:name, :kind, :enabled, :prune, :settings, :last_test_ok, :last_test_error]))'
# %{enabled: true, kind: "local", last_test_error: nil, last_test_ok: true,
#   name: "NAS", prune: true, settings: %{"path" => "/mnt/nas/kiln"}}
```

`kind` is `"local"`, `"rclone"` (settings `"remote_name"` and `"path"`),
`"s3"` (settings `"endpoint"`, `"region"`, `"bucket"`, `"prefix"` and
`"path_style"`, a boolean; secrets `"access_key_id"` and
`"secret_access_key"`), `"sftp"` (settings `"host"`, `"port"`,
`"username"` and `"path"`; secrets `"password"` and `"private_key"`),
`"webdav"` (settings `"url"` and `"username"`; secret `"password"`), or a
plugin's kind; secret fields go in a `secrets:` map beside `settings`. A refused save is `{:error, %Ash.Error.Invalid{}}` with the
messages in the table [below](#what-can-go-wrong-with-a-destination). The
other calls, each with `actor: admin`:
`KilnCMS.Backups.list_backup_destinations/1`,
`get_backup_destination(id, actor: admin)` (`{:ok, nil}` when there is
none), `update_backup_destination(d, %{enabled: false}, actor: admin)` and
`destroy_backup_destination(d, actor: admin)`. For a second change, use the
record `update` returns; an older copy is refused as changed meanwhile
(`Ash.Error.Changes.StaleRecord`, #2952). A test that fails still
returns `{:ok, d}`, with `last_test_ok: false` and the reason in
`last_test_error`.

An SFTP destination must be created with `enabled: false` and its host key
trusted before it is enabled, as on the tab
([Back up to an SFTP server](#back-up-to-an-sftp-server)). Read the key,
compare `scanned.fingerprint` with what `ssh-keygen -lf` prints on the
server, and only then trust it:

```elixir
{:ok, scanned} = KilnCMS.Backups.scan_destination_host_key(d.id, actor: admin)
# scanned.algorithm, scanned.fingerprint ("SHA256:…"), scanned.previous_fingerprint

{:ok, d} =
  KilnCMS.Backups.trust_backup_destination_host_key(
    d,
    scanned.algorithm,
    scanned.fingerprint,
    :scanned,
    %{previous_fingerprint: scanned.previous_fingerprint, scanned_for: scanned.scanned_for},
    actor: admin
  )

{:ok, d} = KilnCMS.Backups.update_backup_destination(d, %{enabled: true}, actor: admin)
```

`scan_destination_host_key(d.id, actor: admin, fingerprint: "SHA256:…")`
looks for the key with the fingerprint you expect instead, as **Look for
it** does, and answers `{:error, :no_match}` when the server has none.
Trust a key found that way with `:entered` in place of `:scanned`, which
the security log records.

### When a backup reaches only some destinations

A backup that reached at least one of its destinations but not all of them
**succeeds, partly off-site**. Its local files are as good as any backup's,
and at least one copy left the host, so it still counts as the last good
backup; but a destination you added for safety has stopped receiving
backups, so it raises the backup alarm. The reasoning is in
[ADR 0063](decisions/0063-each-backup-destination-is-its-own-step-and-a-run-that-reaches-only-some-is-partly-off-site.md).

Where it shows:

- **History:** the row is `Succeeded` and badged **Partly off-site**. Each
  destination is a chip with how it fared ("NAS · failed"); hover a failed
  one for its error.
- **Backups page:** the headline, in the alarm's red, adds "The last backup
  reached 1 of 2 off-site destinations — NAS failed", and **Where backups
  go** lists each destination of the last in-app backup with its error.
- **Home page:** platform admins' backup strip turns red with the same line.
- **The run's log:** "Partly off-site: reached 1 of 2 destination(s); not
  reached: NAS", also logged as an error on the server, with the
  `[:kiln_cms, :backups, :offsite, :partial]` telemetry event.

**Re-send it, or take a new backup.** It succeeded, so **Resume** isn't
offered: that is for failed, interrupted and canceled runs. Fix the
destination (its error and its **Test** button say what is wrong), then
either click **Re-send** on its History row, which sends this backup's files
to the destinations it missed ([below](#re-send-a-partly-off-site-backup)),
or **Back up now** or wait for the next backup, which tries every
destination again. The alarm clears when an in-app backup reaches all its
destinations, a re-send included.

It also clears once none of the failed destinations is configured any more:
a destination you removed or disabled since, or a `BACKUP_RCLONE_REMOTE`
you unset, is one nobody can fix, so it no longer holds the alarm up
(History still shows the run as it was). Another failed destination that
is still configured keeps it, and the line counts the removed ones beside
it: "The last backup reached 1 of 3 off-site destinations — NAS failed (1
more failed and was removed since)". When nothing at all is configured
any more, the Backups page says, in a neutral tone, "No off-site
destination is configured now: new backups stay in BACKUP_DIR only." That
line shows only in this alarm's context: when the last backup was partly
off-site or not copied off-site, never for a complete one or for a
deployment that never had a destination. When
the destinations can't be read for this check, the alarm stays as it is,
and Kiln emits `[:kiln_cms, :backups, :status, :destinations_unreadable]`
(metadata `error`, the error's module) on every status read while they
can't, with a warning logged at most once every 15 minutes.

A backup that reached **none** of its destinations fails, as a failed
`BACKUP_RCLONE_REMOTE` copy always did, with "Off-site copy FAILED to every
destination (2): NAS: …; offsite-b2: …" naming each one, and it can be
resumed.

Two other badges and states:

- **Off-site unknown:** a succeeded backup that recorded no outcome for its
  destinations, which happens when a node of an older release finished it
  during an upgrade. Check the destinations, and take a new backup.
- **The stored destinations couldn't be read** when the backup started
  (the database refused the read four times): the backup is sent to
  `BACKUP_RCLONE_REMOTE` alone, if it is set, and records "Couldn't read the
  backup destinations; this backup is sent only to BACKUP_RCLONE_REMOTE".
  It reads partly off-site, never complete, whatever the env remote did.
  With no `BACKUP_RCLONE_REMOTE`, nothing was copied off-site: the backup
  still **succeeds**, since its local files are good, but its off-site
  outcome is failed. History badges it **Not off-site**; the Backups page
  and the Home strip say "The last backup was not copied off-site:
  couldn't read the backup destinations, and BACKUP_RCLONE_REMOTE was not
  set" in the alarm's red; and the run's log says "Not copied off-site:
  couldn't read the backup destinations, and BACKUP_RCLONE_REMOTE is not
  set; this backup is only in BACKUP_DIR", also logged as an error on the
  server, with the `[:kiln_cms, :backups, :offsite, :failed]` telemetry
  event (metadata `stamp`, `chain`, `reason: :destinations_unreadable`).
  A run an earlier release recorded as partly off-site this way ("reached 0
  of 1") reads the same. The alarm counts while any stored destination is
  enabled. **Re-send** sends such a backup to the stored destinations that
  are enabled now and that it has no entry for; they replace its
  "Stored destinations" entry ([below](#re-send-a-partly-off-site-backup)).

### Re-send a partly off-site backup

A backup that is **Partly off-site** or **Not off-site** can be sent again to
the destinations it missed, once you have fixed them (#2949). The files sent
are the backup's own, as they are in `BACKUP_DIR`: nothing is dumped or
archived again, and the run stays `Succeeded`. The reasoning is in
[ADR 0071](decisions/0071-a-partly-off-site-backup-is-completed-by-a-re-send-that-holds-the-backup-lock-and-never-changes-the-runs-status.md).

1. Open **Backups** (`/editor/backups`) as a platform admin.
2. In **History**, click **Re-send** on the backup's row. The button shows
   when the row is badged Partly off-site or Not off-site, its files are on
   this server's disk ("on disk"), every artifact verified, and at least one
   destination it missed is still configured.
3. Confirm "Re-send this backup to `<destinations>`? Each file is checked
   against its recorded checksum before it is copied." When the backup is
   older than `BACKUP_KEEP_DAYS` and a destination it goes to prunes, the
   question adds "It is older than 14 days, so retention on `<destination>`
   may remove it there again after the next backup": retention there treats
   it like any other backup of its age.
4. The page says "Re-send started — this page updates when it finishes."
   (naming any destination it skips, below). The strip says "Re-sending
   off-site (1 of 2: NAS)", and the row is badged **Re-sending…** until it
   is done.

Where it goes: every destination whose entry on the run is failed (or
pending), in the run's order, that is configured now. A stored destination
you deleted or disabled since, or a `BACKUP_RCLONE_REMOTE` you changed or
unset, is **skipped**: the run's log says "Skipped NAS: removed or disabled
since this backup; its outcome stays failed", and its entry keeps the
failure. A "Stored destinations" entry (the destinations couldn't be read
when the backup ran) stands for the stored destinations enabled now that
the run has no entry for. With none, it is skipped too: the log says
"Skipped Stored destinations: no stored destination is enabled now that
this backup has no entry for; its outcome stays failed", and the page adds
"The destinations this backup couldn't read were skipped: no stored
destination it has no entry for is enabled now."

What it does for each destination, one step job after another under the
backup lock:

- Reads each file again and compares it with the sha256 recorded when the
  backup verified it, immediately before each copy (ADR 0043), then copies
  it. A stored destination that took a file in an earlier attempt of the
  same re-send is not sent it again.
- Records the destination's outcome on the run, and the outcome of each
  file, as the backup would have; then runs that destination's retention,
  as after a backup.
- When it is done, writes the off-site outcome the destinations now add up
  to (**Complete** when every one is reached), says "Re-send of `<stamp>`
  done: reached 2 of 2 destination(s); off-site now complete" in the run's
  log, and releases the lock.

What it never does: change the run's status, error or finish time; write
`manifest.json` (with the one exception below); rebuild a file. The run's
error, if any, stays as it was.

**A file that changed on disk is refused.** The re-send stops there: that
destination is recorded failed ("REFUSED for 1 file: …"), the artifact is
marked **unverified** on the run, and in `manifest.json` too when the
manifest is still this backup's (as `scripts/backup.sh` does when it
refuses a copy). A checksum sidecar that changed or no longer parses
counts the same, for the files it covers. The run is written first and the
manifest after, from what the run says, so the two never disagree. The file
is left where it is, under its own name: it is the backup's only copy, and
nothing will rebuild it. The last-good markers
are synced again, so an unverified backup stops counting as the last good
one. Something other than the backup wrote to `BACKUP_DIR`: find out what
before you trust this backup.

**A file that is gone** stops the re-send as "Re-send refused:
`<name>` is no longer in BACKUP_DIR; nothing was sent" (before the first
copy) or records the destination as "not sent: `<name>` no longer in
BACKUP_DIR" (during one). The backup is not marked unverified: a missing
file says nothing about whether it verified. Take a new backup.

**A file that can't be read** (its permissions, an I/O error) stops the
re-send with "Re-send stopped: couldn't read `<name>` (…) in BACKUP_DIR; it
was not sent, and the backup is not marked unverified". Fix the file's
permissions or the disk, then **Re-send** again.

**A server that stops while the re-send finishes** (after its last write
to the run, before it released the lock): the step that takes over only
finishes it (the manifest, the work directory, the markers, the lock); it
sends nothing again and adds nothing to the run's log.

While it runs:

- It holds the backup lock. **Back up now**, or a scheduled backup, queues
  behind it as behind any backup. Another **Re-send** is refused: a re-send
  is never queued.
- **Cancel** on the strip stops it. Confirm "Stop this re-send? What was
  already sent stays recorded." The page says "Re-send canceled. What it
  already sent stays recorded." The run's log says "Re-send canceled by a
  platform admin" (who is in the instance security log's **Backup
  canceled** event, with `resend: true`); a destination it reached stays
  reached. **Re-send** on the same row is refused for about two and a half
  minutes after a Cancel, as **Resume** is
  ([Cancel a running backup](#cancel-a-running-backup)). The plain
  **Cancel** of the run is refused while a re-send runs ("cancel the
  re-send instead"). Once the re-send has started its last write, its
  Cancel is refused with "Too late to cancel: the re-send is finishing."

What the page can say when you click **Re-send**:

| Message | Meaning |
|---|---|
| "A backup or another re-send is running. Re-send this backup once it finishes: a re-send is never queued." | The backup lock is held. |
| "This backup is being re-sent right now." | A re-send of it holds the lock (a second click). |
| "That backup can't be re-sent: its files in the backup directory are gone, pruned or no longer verified." | Retention pruned its local files, or an artifact is not verified. |
| "Every destination this backup missed was removed or disabled since, so there is nowhere to re-send it." | Nothing it missed is configured now. |
| "This backup's re-send was canceled moments ago. Re-send it again in N seconds: …" | Its re-send was canceled less than two and a half minutes ago. |
| "Couldn't read the backup destinations. Try again in a moment." | The destinations table couldn't be read. |
| "In-app backups are turned off (BACKUP_ENABLED)." | `BACKUP_ENABLED=false`: a re-send is refused then. |
| "That backup can't be re-sent." | Anything else: it isn't partly off-site, it has no backup directory id (a run from before #2539), or it no longer exists. |

From a release console, as the backup system actor:

```elixir
KilnCMS.Backups.resend_offsite("20261118-031700", KilnCMS.Backups.system())
# {:ok, %{status: :started, chain: "5f0c…", targets: ["NAS"], skipped: [],
#        unreadable_skipped?: false}}
```

It returns `{:error, reason}` for the refusals above (`:busy`,
`:in_flight`, `:pruned`, `:unverified`, `:nothing_to_send`,
`{:canceled_recently, seconds}`, `:destinations_unreadable`, `:disabled`,
`:not_partial`, `:no_dir_id`, `:no_such_run`, `:invalid_stamp`).
`KilnCMS.Backups.await/2` doesn't follow a re-send: its run is never
`running`. Watch `[:kiln_cms, :backups, :resend, :stop]` or the run's log.

The re-send's steps run on a node with the backup's directory, as a
backup's steps do ([Which node runs a step](#which-node-runs-a-step)). A
node that stops while it runs is handled like any step's: its step is
taken back and requeued, and with no attempts left the re-send stops with
"Re-send stopped: Interrupted: …" in the run's log. Nothing else changes:
no failure manifest is written for a re-send, by any node.

### Retention on a destination

With **Delete its old backups (retention)** ticked, a destination is pruned
right after each backup reaches it, by the same keep rules as `BACKUP_DIR`
([What retention deletes and what it keeps](#what-retention-deletes-and-what-it-keeps)):
`BACKUP_KEEP_DAYS`, the schedules' keep settings, and never the newest
verified or newest complete backup of each component that destination
holds. A `.keep` recovery point in `BACKUP_DIR`, or a
[hold before an editor operation](#backups-held-before-an-editor-operation),
keeps that backup on every destination too. The markers themselves are never copied to a destination.

To see what the next pass would delete on each destination whose pruning is
on, run `bin/backup prune`: it runs this retention as a dry run, listing the
destination and deleting nothing
([See what retention would delete](backup-cli.md#see-what-retention-would-delete)).

**It deletes only what this server's backup directory sent there.** A
backup is deleted from a destination only when its History row was made by
an in-app backup (not imported from a cron backup), records it being sent
to that destination, and was made in the backup directory whose
`.kiln-dir-id` this server has now
([Several nodes and the backup lock](#several-nodes-and-the-backup-lock)), or
in a directory the destination adopted for it (below). Anything else that
looks like a Kiln backup there (another installation sharing the bucket, a
cron backup copied by hand, a History row with no backup directory, as
every backup made before v1.10.0 has) is left
alone, and each run's log names it: "Retention on NAS left 2 old backup(s)
no in-app backup of this backup directory sent there: db 20261101-031700,
media 20261101-031700". The reasoning is in
[ADR 0064](decisions/0064-retention-on-a-backup-destination-deletes-only-what-this-installation-sent-there.md).

The backup directory matters because the destinations and the History rows
live in the database: a database restored on another server brings both
with it. Without the directory rule, that server's in-app backups would
prune the original server's backups on every destination as if they were
its own. With it, the restored copy's backup directory has an id of its
own, so it deletes nothing the original server sent.

**Backups another backup directory sent are kept, and said so.** The run's
log has "Retention on NAS kept 3 backup(s) sent by another backup directory
(see Destinations)", and the destination's row on the **Destinations** tab
lists those directories under **Backups from other backup directories**:
the first 8 characters of each directory's id (the whole id on hover), how
many backups it sent there, and when the last one started. A directory a
running server still reports is never listed: that server prunes its own
backups.

<a id="adopt-another-backup-directory"></a>

**Adopt a directory only when its server is gone.** Tick **Let this server
prune these backups — only if that server is retired or this installation
moved here.** next to a directory, and from the next pass this server's
retention deletes that directory's old backups on that destination too, by
the same keep rules. Untick it to stop; a pass already running reads the
row again just before it prunes, and again before deleting each backup an
adopted directory sent, so either change is obeyed by the backup in flight. Each change is in the instance security log
(`backup_destination_adoptions_changed`).

- **An adoption counts only on the servers running when it was made.** It
  records the backup directories every live server reported at that
  moment, and a server whose `.kiln-dir-id` is not among them ignores it.
  A database restored on another server therefore inherits no adoption;
  adopt again there if that server is really the one that should prune.
- **A directory in use can't be adopted.** One a server reported in the
  last three minutes is refused ("that backup directory belongs to a
  running server, which prunes its own backups"), and so is one when the
  servers can't be read. Stop the old server first.
- At most 50 directories per destination. Only a platform admin can adopt
  one.

To adopt one, as a platform admin, once the server that used it is
stopped for good:

1. Open **Backups** (`/editor/backups`) and choose the **Destinations** tab.
2. On the destination's row, open **Backups from other backup directories
   (N)**. Each directory shows the first 8 characters of its id, and "12
   backups, the last on 2026-11-01 03:17 UTC".
3. Tick **Let this server prune these backups — only if that server is
   retired or this installation moved here.** next to the directory. The
   page says "This server now prunes that backup directory's backups
   there."
4. Do the same on each other destination that holds that directory's
   backups: an adoption is per destination.

From the next backup on, that destination's retention line in the run's
log no longer counts those backups as kept for another backup directory,
and its old ones go by the keep rules. To undo it, untick the box ("This
server no longer prunes that backup directory's backups there.").

The same from a release console, with `admin` and the destination `d`
fetched as in
[Manage destinations from a release console](#manage-destinations-from-a-release-console),
and the whole id, which the row shows when you hover over the short one
(`release:` instead of `adopt:` undoes it):

```elixir
{:ok, d} =
  KilnCMS.Backups.adopt_backup_directories(
    d,
    %{adopt: ["0b5e1c7a-6f1d-4c55-9a2b-3f8e2d7c9a10"]},
    actor: admin
  )

d.adoptions
# [%{"dir_id" => "0b5e1c7a-6f1d-4c55-9a2b-3f8e2d7c9a10",
#    "adopted_by" => ["<this server's .kiln-dir-id>", …],
#    "adopted_at" => "2026-11-21T09:12:00Z"}]
```

A refused change leaves the adoptions as they were. The page says "Nothing
was changed: …" with one of these messages, and a console call returns
`{:error, %Ash.Error.Invalid{}}` carrying it:

| Message | Meaning |
|---|---|
| "that backup directory belongs to a running server, which prunes its own backups" | A server reported that directory in the last three minutes. Stop it, wait three minutes and try again. |
| "no running server reports a backup directory" | No server has a backup directory id yet, so there is nothing to bind the adoption to. Run an in-app backup first. |
| "couldn't tell which backup directories running servers use" | The servers' heartbeats couldn't be read. Try again. |
| "a destination can adopt at most 50 backup directories" | Untick one first. |
| "is not a backup directory id" | From a console: the id isn't a lowercase UUID (capitals and surrounding spaces are fixed for you). |

**Pruning a destination needs a `BACKUP_DIR` that persists.** A container
whose `BACKUP_DIR` is not on a persistent volume gets a new `.kiln-dir-id`
each time it is replaced, and from then on its earlier backups belong to
"another backup directory" and are kept. Put `BACKUP_DIR` on a volume that
survives a deploy. If it was not, adopt the old ids once from the
Destinations tab.

**Moving to a new server.** Retire the old server first, so it stops
backing up and pruning. Then either copy the old `BACKUP_DIR`'s
`.kiln-dir-id` (with the rest of the directory) to the new server before
its first in-app backup, so it carries on as the same directory, or let the
new server start a directory of its own and adopt the old one on each
destination. Don't run both servers against one id: they would prune each
other's backups. The env remote has no row to adopt on: for it, copy
`.kiln-dir-id`.

It never runs on a destination whose adapter can't list and delete files
(a plugin's says so), and on `BACKUP_RCLONE_REMOTE` only when you turn it on
([Pruning BACKUP_RCLONE_REMOTE](#pruning-backup_rclone_remote)). The
Destinations tab shows **Prunes its old backups** on a row only when a pass
there would prune; a row whose retention is ticked but can't run shows
**Not pruned:** and why (it overlaps `BACKUP_RCLONE_REMOTE` or another
destination, another S3 destination uses a bucket of the same name,
another SFTP destination uses a folder inside or around it and the two
haven't been proven different servers, another WebDAV destination uses a
folder inside or around it, another plugin's destination may write to
the same place ([A plugin's destination](#retention-on-a-plugins-destination)),
it can't be compared with `BACKUP_RCLONE_REMOTE`, or its adapter can't list
and delete), the same check each pass makes. What it did
is on the run's log:

| Log line | Meaning |
|---|---|
| "Retention on NAS removed 4 file(s) from 2 backup(s)" | Those backups were deleted there, and are marked `pruned` for that destination in History. |
| "Retention on NAS kept 3 backup(s) sent by another backup directory (see Destinations)" | Old enough to go, but an in-app backup of another backup directory sent them. Adopt that directory on the Destinations tab if its server is retired ([above](#adopt-another-backup-directory)). |
| "Retention on NAS skipped: couldn't read the backup directory's id (…); nothing was deleted" | `BACKUP_DIR` has no `.kiln-dir-id` yet, or one that isn't an id. The first in-app backup creates it; a file that holds something else must be fixed or removed by hand. |
| "Retention on NAS skipped: it overlaps BACKUP_RCLONE_REMOTE; nothing was deleted" | The destination is, contains or is inside the env remote, which changed since the destination was added. Point the two at separate places. |
| "Retention on NAS skipped: it overlaps another backup destination; nothing was deleted" | Two destinations share a place. Delete one. |
| "Retention on Bucket skipped: another S3 backup destination uses a bucket of the same name; the app can't tell whether it is the same store; nothing was deleted" | Another S3 destination names a bucket of the same name on another endpoint host or port, with a prefix inside or around this one ([Retention on an S3 bucket](#retention-on-an-s3-bucket)). Give the two separate prefixes, or untick retention on both. |
| "Retention on NAS skipped: another SFTP backup destination uses a folder inside or around this one's; the app can't tell whether it is the same server until both trust host keys of the same type that differ, and each has passed a Test of its trusted key since the later of the two was trusted, and since either last refused a contact; nothing was deleted" | Another SFTP destination's path is inside or around this one's, on any host, port or login ([Retention on an SFTP server](#retention-on-an-sftp-server)). If they are different servers, press **Test** on both ([Let two SFTP destinations on different servers both prune](#let-two-sftp-destinations-on-different-servers-both-prune)); otherwise give the two folders side by side, or untick retention on both. |
| "Retention on NAS skipped: couldn't record that an SFTP server was refused for another host key (…); no SFTP destination is pruned until it is; nothing was deleted" | The database didn't answer when a changed host key was met, nor when retention tried again. Nothing was deleted. Fix the database; the next backup records the refusal and goes on ([When the server's host key changes](#when-the-servers-host-key-changes)). |
| "Retention on Cloud skipped: another WebDAV backup destination uses a folder inside or around this one's on another host, port or account; the app can't tell whether it is the same server; nothing was deleted" | Another WebDAV destination's folder is inside or around this one's, on any host, port or username ([Retention on a WebDAV server](#retention-on-a-webdav-server)). Give the two folders side by side, or untick retention on both. No Test lifts it. |
| "Retention on Store skipped: another plugin's backup destination, or one of this kind whose location can't be told, may write to the same place; the app can't compare them; nothing was deleted" | A plugin's destination whose plugin tells where it writes, while a destination of another plugin's kind (enabled or not, its plugin installed or not) or one of its own kind that can't tell is stored ([A plugin's destination](#retention-on-a-plugins-destination)). Delete the other destination if it is no longer used, or untick retention on this one. |
| "Retention on Store skipped: its plugin didn't say in time where it writes; the next backup asks again; nothing was deleted" | The destination's plugin was asked where the destination writes and didn't answer within a second, so Kiln can't tell whether another one overlaps it. Nothing to do if it clears on the next backup. If it stays, the plugin blocks: update it or tell its author, or untick retention on this destination. |
| "Retention on Store skipped: a plugin didn't say in time, or failed, when asked whether this destination can be pruned (the server log names it); …; nothing was deleted" | A plugin was asked what its destinations can do and didn't say within a second, or crashed, so Kiln can't tell whether files there may be deleted. The Destinations tab names the plugin module. Nothing to do if it clears on the next backup. If it stays, update the plugin or tell its author. |
| "Retention on NAS skipped: can't confirm it doesn't overlap BACKUP_RCLONE_REMOTE; nothing was deleted" | A plugin's destination, whose location Kiln can't compare, or an S3, SFTP or WebDAV destination, which can't be compared with an rclone remote, while `BACKUP_RCLONE_REMOTE` is set ([Retention on an S3 bucket](#retention-on-an-s3-bucket), [Retention on an SFTP server](#retention-on-an-sftp-server), [Retention on a WebDAV server](#retention-on-a-webdav-server)). Untick retention on it and prune it yourself, or unset the env remote. |
| "Retention on NAS skipped: couldn't list the destination (…); nothing was deleted" | The listing failed, or took longer than 10 minutes ("… timed out after 10 min"). Nothing is deleted on a guess. |
| "Retention on NAS removed … , then stopped: couldn't delete … (…)" | A delete failed, or took longer than 60 seconds; the pass stopped there. The next backup tries again. A delete stopped at its time limit may still have removed that file at the store: the next pass no longer lists it, so nothing is lost. |

A skipped or stopped pass is also a line in the **Backups** page's
headline and on **Home**'s red backup strip, "Retention on NAS was skipped
on the backup of 2026-11-16 02:00 UTC: … Nothing was deleted there, so
backups will build up there until this is fixed.", until a clean pass on
that destination, or until you untick retention on it, disable it or
delete it (#2487). It emits the same
`[:kiln_cms, :backups, :retention, :skipped]` and `… :stopped` events as
local retention, with `scope: :destination` and the destination's key
([When retention is skipped or stops](#when-retention-is-skipped-or-stops)).

A failed or skipped pass doesn't change the destination's upload status:
the backup reached it. A backup that later fails at another destination
may already have pruned the destinations before it; only older backups
the keep rules allowed deleting go.

**Each listing and each delete has its own time limit** (#2950): 10
minutes for the listing, 60 seconds for each delete, or the off-site
step's own deadline when that comes first. A store that hangs on one call
costs that destination's retention, not the rest of the backup. The
server log has how long each listing took ("Retention on dest:…: the
listing took 1234 ms", at the info level). The upload sweep's aborts of
unfinished uploads ([Resumable uploads](#resumable-uploads)) have a
60-second limit each in the same way.

<a id="pruning-backup_rclone_remote"></a>

#### Pruning BACKUP_RCLONE_REMOTE

The app doesn't prune `BACKUP_RCLONE_REMOTE` unless you set
`BACKUP_RCLONE_REMOTE_PRUNE=true` (#2950). With it on, each in-app backup
prunes the env remote right after copying to it, by the same keep rules
as above, deleting only backups that **an in-app backup of this server's
backup directory** sent there: its History row was made by the app (not
imported from a cron backup), records the copy to this remote, and was
made in the backup directory whose `.kiln-dir-id` this server has now.
Backups that `scripts/backup.sh` copied there, or that another server or
installation sent, are left and named in the log: "Retention on r2:kiln
left 3 old backup(s) no in-app backup of this backup directory sent
there: …". Prune those yourself, or with a lifecycle rule. The env remote
has no row on the Destinations tab, so another directory can't be adopted
there: when you move to a new server, copy `.kiln-dir-id` with the rest of
`BACKUP_DIR` ([Moving to a new server](#adopt-another-backup-directory)).

- **It does nothing on a cron-only install.** Only the app's own off-site
  step reads the switch; `scripts/backup.sh` never prunes the remote.
- **It is refused while any stored destination could share the remote's
  place.** Every row on the Destinations tab counts, enabled or not: one
  that overlaps the remote, an S3 destination (the remote could name the
  same bucket), an SFTP or WebDAV destination (the remote could reach the
  same server), or a plugin's destination (whose location can't be told, or
  can't be compared with an rclone remote).
  Each pass is then skipped with "Retention on r2:kiln skipped: …;
  nothing was deleted", and the env row on the Destinations tab says
  "BACKUP_RCLONE_REMOTE_PRUNE is on, but nothing is pruned here: …".
  Delete or move that destination to let it run. The headline line this
  leaves is kept per backup directory, since what a pass may delete there
  is: on servers with separate backup directories sharing one remote, one
  server's clean pass doesn't clear another's line, and a line for a
  directory no live server has any more isn't shown. A remote with no `name:`
  (a plain path) is compared as a directory, so it overlaps a **Directory
  on this server** destination at or around the same path; a remote named
  through an inline backend (`:local:/mnt/backups`) is compared by that
  name, so point the two at places you know to be separate.
- The env row on the Destinations tab says whether it is on: "The app
  doesn't prune it: BACKUP_RCLONE_REMOTE_PRUNE is off", or, with a
  **Prunes its old backups** badge, "In-app backups delete the old backups
  they sent here".

### Keep destination credentials outside Kiln

In a full loss, the database that lists your destinations is one of the
files on them. Keep, outside Kiln and with `SECRET_KEY_BASE` (in the same
password manager), what you need to reach each destination without the app:
where it writes, and its credentials.

- **Rclone remotes** keep their credentials in rclone's configuration
  (`rclone.conf` or `RCLONE_CONFIG_<NAME>_*`), never in the database. Back
  that configuration up as you would the app's environment.
- **An S3 destination's** endpoint, bucket, prefix and region are on its
  row; keep them, and the key pair (or a way to make a new one), outside
  Kiln. Its two keys are secret fields, stored as below.
- **An SFTP destination's** host, port, username and path are on its row,
  and so is the host key a platform admin trusted. Keep them, the password
  or private key, and the server's fingerprint (`ssh-keygen -lf` on the
  server) outside Kiln. Its password and private key are secret fields,
  stored as below.
- **A WebDAV destination's** folder URL and username are on its row. Keep
  them and the password (or a way to make a new app password) outside
  Kiln. Its password is a secret field, stored as below.
- **A plugin's destination** may have secret fields. Those are stored in
  the database, encrypted with a key derived from `SECRET_KEY_BASE`, and
  never shown again. Rotating `SECRET_KEY_BASE` keeps them with
  `PREVIOUS_SECRET_KEY_BASE` and `mix kiln.vault.reencrypt`
  ([secrets-rotation.md](secrets-rotation.md#data-at-rest-re-encrypt-before-you-retire-the-old-value)).
  A database restored under another `SECRET_KEY_BASE` can't open them: each
  backup then records that destination failed with "credentials can't be
  decrypted (was SECRET_KEY_BASE changed?); re-enter them". Open **Edit**,
  enter the secret fields again and **Save destination**.

### What can go wrong with a destination

An S3 destination's own messages are in
[What can go wrong with an S3 destination](#what-can-go-wrong-with-an-s3-destination),
an SFTP destination's in
[What can go wrong with an SFTP destination](#what-can-go-wrong-with-an-sftp-destination),
and a WebDAV destination's in
[What can go wrong with a WebDAV destination](#what-can-go-wrong-with-a-webdav-destination).

When saving (the form shows the message under the field, or above the form):

| Message | Meaning |
|---|---|
| "… is not under BACKUP_LOCAL_DESTINATION_ROOTS (…)" | The path is outside every root. Pick a directory under one, or add a root to the variable. |
| "… overlaps BACKUP_DIR (…); choose a directory outside it" (or `MEDIA_DIR`, `priv/static`, the uploads directory, the private uploads directory) | The path is inside, equal to, or above one of the app's own directories. |
| "… is a symbolic link; a destination's path must have none" | A component of the path is a link. Use the real path. |
| "… does not exist on this server" | The root itself, or a component above it, is missing on the node serving the page. |
| "the path must be absolute", "the path must not contain .." | As it says. |
| "rclone has no remote named nas; define it in rclone.conf first" | `rclone listremotes` on this node doesn't list it. Define the remote, then save again. |
| "the remote name must be the name of a remote in rclone.conf, without a colon" | **Remote name** holds something a plain remote name can't: a colon, a comma or a slash (so no connection string or local path), or it doesn't start with a letter, a digit or `_`. Name a configured remote. |
| "rclone is not installed in this image" | The image has no `rclone` ([It needs the client tools in the image](#it-needs-the-client-tools-in-the-image)). |
| "this is, contains or is inside another destination; choose a place of its own" | It overlaps `BACKUP_RCLONE_REMOTE` or a stored destination. |
| "at most 8 destinations can be enabled" | Disable or delete one first, or save this one unticked. |
| "where a destination writes can't be changed; add a new destination instead" | A change to the location sent from outside the form. |
| "with these settings the plugin can't tell where the destination writes, so Kiln can't check that it stays in the same place; add a new destination instead" | Your edit to a plugin's destination took away what its plugin needs to say where it writes ([A plugin's destination](#retention-on-a-plugins-destination)). Undo that change, or add a new destination. |
| "a plugin didn't answer in time, or failed, when asked about this kind of destination; nothing was saved, try again" | A plugin was asked what kinds of destination it adds, or what their settings are, and didn't say within a second. The Destinations tab names the plugin module and what it was asked. Save again. If it stays, update the plugin or tell its author. Renaming, disabling and turning retention off work meanwhile. |
| "the plugin didn't say in time where its destinations write; nothing was saved, try again" | The plugin didn't answer within a second, so Kiln couldn't check that the destination stays where it is and overlaps no other. Save again. If it stays, the plugin blocks: update it or tell its author. |
| "the stored credentials can't be decrypted (was SECRET_KEY_BASE changed?); enter them again" | Enter every secret field again ([above](#keep-destination-credentials-outside-kiln)). |
| "the other backup destinations couldn't be read; try again" | The checks for the cap and overlaps couldn't read the list. Nothing was saved. |
| "This destination was changed since you opened it, so nothing was saved. …" | Someone saved it after you clicked **Edit** ([above](#send-backups-to-several-destinations)). Cancel, edit it again, and redo your change. |
| "Only a platform admin can change backup destinations." | Your account is no longer a platform admin. |

On a backup's run, as a destination's error (the chip's tooltip, and the
**Last in-app backup off-site** list):

| Error | Meaning |
|---|---|
| "FAILED for 2 files: kiln-db-20261115-031700.dump (…), …" | Those files' copies still failed on the step's last attempt, or one of them failed permanently on an earlier one. In the brackets is each one's reason: rclone's output, the adapter's error, or one of the reasons below. |
| "REFUSED for 1 file: kiln-media-20261115-031700.part02.tar.gz (changed on disk after this backup verified it (…))" | The file changed after the backup verified it, and the whole backup failed ([When an off-site copy is refused](#when-an-off-site-copy-is-refused)). |
| (in the brackets) the adapter's own sentence, on the first attempt | The adapter said no retry fixes it (the bucket doesn't exist, the credentials are refused for good). The chip's tooltip ends "Failed at once: the destination said no retry fixes this." (#3084). The destination failed at once, without waiting for the backup's other attempts, and the backup went on to the next destination ([Resumable uploads](#resumable-uploads)). Fix what it names; the next backup tries it again. |
| (in the brackets) "… timed out after …" | A call ran past what was left of the step's run time, or past `call_timeout` ([below](#how-long-a-destination-may-take)). The rest of that destination's files wait for the next attempt. |
| (in the brackets) "Local destinations are off: BACKUP_LOCAL_DESTINATION_ROOTS is not set", "… does not exist on this server" | The node that ran the backup has no roots, or not this directory ([above](#let-backups-be-written-to-a-directory-on-this-server)). |
| "removed or disabled during this backup" | The destination was deleted or disabled after the backup started. |
| "not attempted: its off-site step never ran" | A node of an older release ran the off-site step during an upgrade. |
| "rclone is not installed in this image" | The node that ran the backup has no `rclone`. No retry fixes it, so it fails at once. |
| "credentials can't be decrypted (was SECRET_KEY_BASE changed?); re-enter them" | [Above](#keep-destination-credentials-outside-kiln). |
| "a plugin didn't answer in time, or failed, when asked about this kind of destination (the server log names it)" | The plugin is installed but didn't say within a second which kinds of destination it adds, or crashed, so nothing was sent there. Kiln tries again within the backup. If it stays, update the plugin or tell its author. Your other destinations are sent to; when the plugin was too slow, except those of plugins registered after it. |
| "the adapter for this destination is not installed (was its plugin removed?)" | A plugin's destination whose plugin is gone. Reinstall it, or disable or delete the destination. |
| (in the brackets) "stopped before the step's time ran out; it resumes when the backup is resumed or runs again" | A resumable adapter stopped at the step's deadline on the step's last attempt (or with the destination failed for another reason), having recorded how far it got. The upload stays recorded: a Resume of the backup, or the next backup, continues it. |
| (in the brackets) "stopped before the step's time ran out; it is sent again when the backup is resumed or runs again" | The same, from a destination whose uploads aren't recorded (`BACKUP_RCLONE_REMOTE`, or an adapter that can't resume): a Resume of the backup, or the next backup, sends the whole file again. |
| (in the brackets) "a later attempt of this backup took over the upload" | This step lost its lease to a newer one (a retry, or a step that took over from a node that went away), which owns the upload now. |
| (in the brackets) "MyPlugin.BackupDestination.put/3 returned an unexpected value" | A plugin's `put/3` answered something the contract doesn't allow. That file counts as failed; report it to the plugin's author. |

A file stopped at the deadline on an earlier attempt doesn't fail its
destination. The Run log's line for it ends "the upload resumes on the next
attempt" (or "it is sent again on the next attempt", from a destination
whose uploads aren't recorded), and the next attempt continues.

### How long a destination may take

Each upload, listing and delete on a destination may take as long as what
is left of the off-site step's own run time (two hours per attempt) less
five minutes, kept to record the outcome; a call that runs past it is
stopped and counts as that destination's failure for the attempt. To stop
a hanging destination sooner, cap every call:

```elixir
# config/runtime.exs (or your overlay's config/project.exs)
config :kiln_cms, KilnCMS.Backups.Destination, call_timeout: :timer.minutes(30)
```

The cap applies to each call, so a large media set with many parts still
gets as many calls as it has files. A Test is held to 30 seconds and the
adapter's checks on Save to 30 seconds, whatever the cap.

### Resumable uploads

A large file can be cut off part-way to a destination: the step's time runs
out, the connection drops, the node goes away, or a newer step takes the
backup over. On a destination whose adapter can resume, the next attempt
continues that upload from where it stopped instead of sending the whole
file again (#2223).

**Which destinations resume.** An **S3-compatible storage** destination
([Back up to S3-compatible storage](#back-up-to-s3-compatible-storage)), and
a plugin's adapter that opts in ([below](#a-plugin-opts-in)). A **Directory
on this server**, an **Rclone remote** and `BACKUP_RCLONE_REMOTE` send each
file whole, as before, and so does a **WebDAV server**
([How an upload to a WebDAV server works](#how-an-upload-to-a-webdav-server-works)). There is nothing to configure. The upgrade only needs
`mix ash.migrate`, which creates the `backup_uploads` table.

**What is recorded, and where.** One row in `backup_uploads`, in Kiln's
database, per file being uploaded to a destination
(`KilnCMS.Backups.Upload`). It holds:

- the destination's key, which is its id plus a fingerprint of where it
  writes, so a row never follows a destination to another place;
- the file's directory (`db` or `media`), name and backup stamp, and the
  size and SHA-256 it verified with;
- the adapter's checkpoint and how far the upload got (`bytes_done`);
- the status: `open`, `abandoned`, `completed` or `aborted`;
- the Oban job and attempt of the step that owns it, how many steps have
  worked on it, and the last error.

The checkpoint is the adapter's own small state, such as the store's upload
id and the parts it has acknowledged. It is at most 8 KiB of JSON and never
a credential. A row is written on the adapter's first checkpoint, so an
upload that never saved one leaves no row. Nothing shows the table: not the
Backups page, not History, not any API. Only the backup pipeline reads or
writes it ([policy matrix](policy-matrix.md#backup-uploads)),
and the staging scrub empties it (`backup_uploads_purged`).

**Only the newest step may continue an upload.** Each row belongs to one
step, named by its Oban job id and attempt. A step may take a row over only
if it is at least as new as the owner: a retry of the same job (a higher
attempt), or a step that took the backup over from a node that went away (a
newer job). Job ids and attempts only grow, so ownership only moves forward.
A step that has lost its lease ([Several nodes and the backup
lock](#several-nodes-and-the-backup-lock)) can no longer record progress.
Its next save matches no row, its adapter is told the upload was superseded
and stops, and the progress of the step that took over stands. The reasoning
is in [ADR 0068](decisions/0068-a-resumable-backup-upload-is-recorded-by-the-installation-that-started-it-and-only-it-aborts-it.md).

**Only the same file resumes.** A checkpoint is handed back only for a file
with the size and SHA-256 the upload started with. If the file changed (a
**Resume** rebuilt it), its old upload is abandoned and aborted, and the
upload starts over. An adapter also checks what the store holds before it
trusts a checkpoint.

**A file already there is not sent again.** An adapter may answer that the
destination already holds this file with the same size and SHA-256. Kiln
then records it as sent, exactly as if it had just uploaded it, and the
run's log reads "kiln-db-20261117-031700.dump was already on NAS with the
same checksum; not sent again". A **Directory on this server** answers this
way ([above](#let-backups-be-written-to-a-directory-on-this-server)). Such a
file is then retention's to delete on that destination like any file this
installation sent there. The same stamp and SHA-256 make it the same backup.

**Permanent and transient failures.** An adapter may say a failure is
permanent, meaning no retry fixes it: the bucket doesn't exist, or the
credentials are refused for good. That destination then fails on the
attempt it happened in, without spending the backup's other attempts, and
the backup goes on to the next destination. The adapter's sentence is the
destination's error. Every other failure is transient: a timeout, a dropped
connection, a store that answered 500. The destination is tried again on the
step's next attempt (after 1, 5, then 15 minutes, four attempts in all), and
an open upload is kept, with its error, for that attempt to continue. A
refused file is unchanged by any of this. It still fails the whole backup
([When an off-site copy is refused](#when-an-off-site-copy-is-refused)).

**When Kiln aborts an upload.** On most stores an unfinished upload costs
storage until it is aborted, but an aborted one can't be resumed. Kiln
aborts an upload it recorded only when:

- it failed permanently;
- the file changed since the upload started;
- the destination turned out to hold the file already, while an upload of
  it was under way;
- the sweep finds it abandoned, or open and untouched for four days.

A timeout or a transient error never aborts an upload: the next attempt
needs it. An abort that fails leaves the row `abandoned`, for the sweep to
try again.

**The sweep.** Each time a backup reaches a destination, Kiln aborts that
destination's recorded uploads that were abandoned, or left open and
untouched for four days. Four days is longer than any backup's retries and
reclaims, and than the three-day sweep of old work directories. The sweep
runs before retention, and it runs whether or not **Delete its old backups
(retention)** is ticked. It takes at most 50 uploads per pass, starts no
abort within 30 seconds of the step's deadline for destination calls, and
never touches an
upload of the backup that holds the backup lock. The run's log reads
"Aborted 2 unfinished upload(s) on NAS", with "; 1 couldn't be, and are
tried again later" when some aborts failed. The pass is also the
`[:kiln_cms, :backups, :upload, :swept]` telemetry event, with `aborted` and
`failed` counts and the destination's key as `destination`. Then, whichever
destination was reached, rows that closed (`completed` or `aborted`) more
than 30 days ago are deleted, and so is every row of a deleted destination
once it is 30 days old.

The sweep aborts only uploads that a step of this server's backup directory
opened or took over, or of a directory the destination adopted for this
server ([above](#adopt-another-backup-directory)). An upload that records no
directory (opened before this was recorded) is resumed by no backup, which
sends that file whole instead, and is aborted by the sweep only once it has
been untouched for four days. A database restored on another server carries
the original server's upload rows; its backups neither resume nor abort
those uploads, and send that file whole instead.

**Time limits.**

- **The step: 2 hours.** Each attempt of the off-site step may run two
  hours. Every call to a destination must be done five minutes before that,
  or sooner with `call_timeout`
  ([How long a destination may take](#how-long-a-destination-may-take)). A
  resumable adapter that watches the deadline stops cleanly with its
  progress saved. The file's Run log line then reads "stopped before the
  step's time ran out; the upload resumes on the next attempt", or, on the
  step's last attempt, "…; it resumes when the backup is resumed or runs
  again".
  One that doesn't is killed at the deadline, and its last checkpoint
  stands.
- **A node that dies: 3 hours.** A step whose node died mid-upload is
  rescued by Oban's Lifeline after `KILN_OBAN_RESCUE_AFTER_MINUTES` (180 by
  default), and, if it has attempts left, runs again as the next attempt,
  which continues the upload.
  The step's two hours fit inside that window, so the rescued attempt never
  runs beside the one it replaces. Keep the variable above two hours.
- **A step that is fenced.** When another node reclaims the backup, the old
  step is stopped, its upload stays open, and the step that took over
  continues it. If the old step was still running somewhere, its saves are
  refused, as above.

A resumed upload is on the run's log as "Resumed
kiln-media-20261117-031700.part01.tar.gz on NAS at 268435456 of 1073741824
bytes", or "… from its last checkpoint" when the adapter doesn't report its
progress.

**Set a lifecycle rule on the bucket.** Once you use an S3 destination, or
another S3-style adapter that resumes, also set the bucket's own lifecycle
rule for incomplete multipart uploads, for example "abort incomplete
multipart uploads after 7 days"
([Set a lifecycle rule for unfinished uploads](#set-a-lifecycle-rule-for-unfinished-uploads)). Kiln aborts only the uploads it recorded. It never lists the store's
own pending uploads, so it never aborts:

- an upload cut off before its first checkpoint was saved;
- an upload on a destination you deleted, since Kiln no longer calls it;
- an upload whose row was lost when the database was restored from an
  older backup;
- another installation's uploads in the same bucket.

<a id="retention-on-a-plugins-destination"></a>

#### Retention on a plugin's destination

A plugin's destination prunes as any other does, with these limits:

- **Not while `BACKUP_RCLONE_REMOTE` is set.** Kiln can't compare a
  plugin's store with an rclone remote, which may reach it under any name.
- **If the plugin can't tell where its destination writes**, that is the
  only limit: Kiln can't compare it with anything, so nothing else blocks
  it, and two such destinations of one store aren't refused when you add
  them. Give each a place of its own.
- **If the plugin tells where it writes** (`kiln_plugin` 1.8, KilnCMS 1.16;
  its documentation says so), Kiln holds it to the same rules as its own
  kinds, within the plugin's kind:
  - a new destination that is, contains or sits inside another of the same
    kind can't be saved;
  - an edit can't move a destination: the Save says "where a destination
    writes can't be changed; add a new destination instead". A destination
    saved before the plugin was upgraded is held from its first edit. An
    edit to settings from which the plugin can't tell where it writes is
    refused too. Only a destination whose saved settings already don't tell
    can be edited freely;
  - retention is skipped while another destination of the kind overlaps
    it, and also while a destination of **another plugin's** kind is
    stored, enabled or not, and whether or not its plugin is still
    installed, since Kiln can't compare two plugins' stores. Kiln's own
    destinations never block it, nor it them.

  So upgrading such a plugin can stop pruning that ran before, on a site
  with destinations of two plugins. Delete a destination you no longer use
  to let it run again, or untick retention and prune the store yourself.

<a id="a-plugin-opts-in"></a>

#### A plugin opts in

An adapter resumes when its `supports/0` includes `:resume` and it
implements `abort_upload/3`. It then gets a `Kiln.BackupDestination.Resume`
in `put/3`'s `opts[:resume]`, holding the last checkpoint and a `save`
function to record a new one. An adapter that declares `:resume` without
`abort_upload/3` is never resumed, since Kiln could never free an upload it
started, and `mix kiln.plugins.doctor` says so. What an adapter must do is
under *Backup destinations* in
[plugin-extensibility.md](plugin-extensibility.md#resumable-uploads-in-a-backup-destination).

### Cron backups in parts

`backup.sh media` and `backup.sh all` split media exactly as the app does, with
the same two settings. Nothing needs to change in an existing cron line; to try
it on a host:

1. Optionally add `BACKUP_MEDIA_PART_MB` and `BACKUP_MEDIA_EXCLUDE` to the cron
   environment, beside `MEDIA_DIR` in the cron entry at the top of this page.
   Unset means 400 MB parts and nothing excluded.
2. Run the media phase by hand as the cron user. This is a real backup (no
   manifest, since only `all` writes one); History shows it as a media-only row.

   ```bash
   MEDIA_DIR=/data/kiln/uploads BACKUP_DIR=/var/backups/kiln \
     BACKUP_MEDIA_EXCLUDE=cache \
     ./scripts/backup.sh media
   ```

   It plans first, then writes one part at a time:

   ```text
   ==> Planning media archive of /data/kiln/uploads
   ==> Planned 48211 file(s) in 3 part(s) (cap 400 MB), 112 excluded by BACKUP_MEDIA_EXCLUDE
   ==> Archiving media part 1 of 3 → /var/backups/kiln/media/kiln-media-20261108-031700.part01.tar.gz
       ok: 371M kiln-media-20261108-031700.part01.tar.gz
   …
   ```

3. Look in `$BACKUP_DIR/media/`. A library that fits in one part is one
   `kiln-media-<stamp>.tar.gz`, as before. A bigger one is
   `kiln-media-<stamp>.part01.tar.gz` … `.partNN.tar.gz` plus one
   `kiln-media-<stamp>.sha256` with a line per part. Every file is mode 0600.
4. `backup.sh all` also writes one `manifest.json` entry per part, with `part`
   and `parts_total`, and the run shows as one row in
   [History](#backup-history-2217) with "N parts".

**What it needs.** GNU tar or bsdtar: every part is built from a NUL-separated
file list (`--null -T`), and a tar that cannot read one (busybox) is refused
before any media part is written: "tar cannot read a NUL-separated file list".
In `backup.sh all` the database dump runs first, so it is kept and verified,
the run exits 1, and `manifest.json` records the refusal as the run's error
with the dump as its one artifact. Also
`stat` (GNU or BSD), `xargs`, `mktemp`, `head`, `gzip`, and `sha256sum` or
`shasum`; bash 3.2 or later. `iconv` is used when present to keep error text in
the manifest valid UTF-8. The file lists are built in `TMPDIR` (default `/tmp`)
and removed when the script exits. Planning a very large library in shell takes
longer than the app does, and grows with the number of files.

CI runs the script tests under bash 5 with GNU tar, bash 3.2.57 with GNU tar,
and bash 5 with bsdtar, and checks that busybox tar is refused. BSD
`stat -f %z`, BSD `xargs` and AppleDouble (`._*`) members are checked only on
macOS, which CI does not run;
[system-requirements.md](system-requirements.md#running-the-backup-scripts-on-the-host)
has the details.

**Permissions.** Parts and the sidecar are 0600 from their first byte (the
media phase runs under `umask 077`). The script creates `$BACKUP_DIR/media`
0700 and sets an existing one back to 0700 on every run, as the app does. If
that `chmod` fails (a directory the cron user doesn't own), the run fails:
"could not make `<dir>` private (chmod 700)". If cron and the app run as
different users, one of them cannot write there, so run both as the same user.

**A media folder that can be listed but not entered** (read permission without
execute, such as mode 0644) fails the run in both paths, because none of its
files can be read. The error names the folder, relative to the media directory:
`media folder "<folder>" can be listed but not entered (no execute permission):
fix its permissions, or leave it out with BACKUP_MEDIA_EXCLUDE`.

**A cron run and the app starting in the same second.** A stamp is in use
when any `kiln-db-<stamp>.*` or `kiln-media-<stamp>.*` file is in
`$BACKUP_DIR`, when the app has a `.work/<stamp>` directory (an in-app backup
makes it first, as soon as its start step runs), or when another cron run has
claimed it. The script moves on one second at a time to a free stamp ("Stamp
`<stamp>` is already in use in `<dir>`; this run is `<stamp>`"), claims it by
creating `.claims/<stamp>` (a `mkdir` only one run can win, so two cron runs
cannot share a stamp whatever they back up), and looks for the app's
`.work/<stamp>` once more. The claim is removed when the run exits. After 60
stamps in use the run fails, under the next stamp when that one is free, so
History records the failure. The app moves past a stamp with files or a
claim on disk the same way. A cron run and an in-app backup that check within
the same few milliseconds can still choose the same stamp. A run killed
outright leaves its empty `.claims/<stamp>` behind; it only makes later runs
skip that stamp, and can be deleted.

**When a run fails.** Cron has no resume. If any part fails (`tar` is retried
once from a re-checked list first), or the run is interrupted with `HUP`, `INT`
or `TERM`, the script removes every part it wrote for that stamp, so a partial
set never looks like a backup. A database dump that already finished is kept.
A failed or [refused](#when-an-off-site-copy-is-refused) off-site copy after
the set is complete keeps the set and fails the run, and the files after it are
not copied.

**`HUP`, `INT` and `TERM` stop the run at once (#2847).** The script runs
`pg_dump`, `pg_restore --list`, `tar` and `rclone` in the background and
waits for them, so a signal no longer waits for the dump, part or upload in
progress to finish. It stops that program (`TERM`, then `KILL` if it still
runs about 5 seconds later; a program paused with `kill -STOP` or Ctrl-Z is
resumed first so it can act on the `TERM`), then removes its `.partial`
files and, for `backup.sh all`, writes the failure manifest ("interrupted by
SIGTERM"). A second signal during that cleanup is ignored, so it always
finishes. At a terminal, Ctrl-C reaches the running program through the
script's `TERM`, not directly. One case still waits: a program stuck in the
kernel on a hung mount (a stalled NFS server) ignores both signals until the
I/O returns, and the cleanup waits with it; only `kill -9` of the script ends
that, and its [background loop](#when-a-cron-run-is-killed-outright-2478)
stops the program once it can.

**When a run is killed outright** (`kill -9`, the OOM killer, power loss), no
cleanup runs, and the run's `.partial` files stay behind. It recovers on its
own: see [When a cron run is killed outright](#when-a-cron-run-is-killed-outright-2478).

**`backup.sh verify`** checks the newest media stamp that has no `.partial`
beside it, and names any newer one it skipped ("Skipping media set <stamp>:
still being written, or interrupted"). It fails on parts with no sidecar, and
fails when every media stamp it found is unfinished.

### When a cron run is killed outright (#2478)

A `backup.sh` run that is killed outright (`kill -9`, the OOM killer, a power
cut) runs no cleanup. It leaves its `.partial` files behind: the in-progress
marker `media/kiln-media-<stamp>.sha256.partial`, and the dump or part it was
writing. `backup.sh all` creates the marker before the database dump whenever
`MEDIA_DIR` is set, so a run killed during its dump, or during the dump's
off-site copy, leaves one too. While a `.partial` is there, `backup.sh verify`
skips that stamp's media set and `restore.sh media` refuses it.

**The program it was running is stopped too (#2847).** A `pg_dump`, `tar` or
`rclone` that the killed run started would otherwise run on, writing a
`.partial` that nothing keeps fresh, until `prune` deleted the file under it
and it went on filling disk through the deleted file. The script's background
loop (below) stops it within 5 minutes of the kill: `TERM` first, then `KILL`
if it still runs about 5 seconds later. It only does so when the script is
certainly gone, and only to a process that still runs the same program and
has the loop's own parent (both were adopted by the same process when the
script died), so a process that has since taken the same PID is left alone.
It reads the process's command line and parent with `ps`, or from `/proc`
where `ps` has no `-p` (busybox). Where neither works it goes by the PID
alone. While `ps` can't tell whether the script is alive, the loop keeps
going, and after three such answers in a row it stops without stopping
anything.

What it can't stop:

- a child the script started in the instant before the kill, before it
  recorded the child's PID;
- the commands it does not track: the `head | gzip` that writes an empty
  media part, and those that only read (`find`, `stat`, the `sha256sum` that
  hashes a finished file);
- any child at all if `backup.sh` could not create its record in `TMPDIR`; the
  run then warns "could not create a file in `<TMPDIR>`: a child of this run
  would outlive a kill -9" and carries on.

Nobody has to step in. While a run is alive, a background loop in `backup.sh`
touches every `.partial` of its stamp every 5 minutes, so a run that is slow
(planning a large media tree, a dump waiting on a lock) never looks dead. Once
the loop stops, the files go quiet, and this is what happens, counting from the
newest file of the stamp:

1. **For the first 3 hours** the stamp is pending. History has no row for it,
   and the importer's summary counts it under `pending`.
2. **After 3 hours with every file of the stamp unchanged**, the next import
   records it. An import runs when a platform admin opens **Backups**, in every
   [last-good marker](#the-last-good-marker) sync (every 15 minutes by
   default), and at the start of every in-app backup. History then shows a
   **Failed** run whose error reads "Interrupted: the backup stopped before it
   finished and left .partial files behind". Its log names up to five of the
   files left behind with their age ("No backup has written to this stamp for
   hours; left behind: …"). Its artifacts are the finished files (none if the
   run was killed in its first file), and its components are the kinds of all
   its files, partial or finished. The row is rewritten only if the stamp
   turns out to have finished after all, once (see
   [If the run finished after all](#if-the-run-finished-after-all) below).
3. **After 12 hours with every file of the stamp unchanged**, `backup.sh prune`
   deletes the stamp's `.partial` files and prints the path of each. Prune runs
   at the end of every `backup.sh all` that succeeds and on its own as
   `backup.sh prune`, so with the nightly cron line at the top of this guide
   that is the next night's run; with an hourly cron, about the twelfth run
   after the kill. The stamp's finished files are not touched there: they age
   under `BACKUP_KEEP_DAYS` like any other unit.

What keeps a killed run's `.partial` files from `backup.sh prune`: a
`.work/<stamp>/` directory for the stamp, or any file of the stamp, in `db/` or
`media/`, changed in the last 12 hours. A recovery point (`.keep`) does not:
`restore.sh` refuses a set with a `.partial` beside it, so keeping one would
leave the pinned set unrestorable.

The start of every in-app backup also clears `.partial` files, and reads the
stamp first in the same way. It runs the importer, then removes the `.partial`
files of a stamp that has a History row (the app's own run, or an imported
one) once every file of the stamp is more than an hour old. A cron leftover
with no row yet is left for the importer. A `.partial` whose name carries no
backup stamp is removed once it is an hour old, as before, and so is a
manifest temporary file left at the top of `BACKUP_DIR`: a step's
`manifest.json.<job>-<attempt>.partial`, the app's
`manifest.json.<random digits>.partial`, or `backup.sh`'s
`manifest.json.<pid>-<random>.partial` (#2832), and the app's leftover
`.kiln-dir-id.<uuid>.tmp` (#2849). `backup.sh prune` removes the
same files once they are an hour old. The plain `manifest.json.partial` of an
older `backup.sh` is removed by neither
([Temporary files](#temporary-files-and-the-trash-directories)). The start of
an in-app backup also empties the
[trash directories](#temporary-files-and-the-trash-directories).

**If the stamp was never read.** With the marker sync turned off
(`KILN_BACKUP_MARKER_SYNC_CRON=false`) and nobody opening the Backups page, or
with the host's app down for more than 12 hours after the kill, `prune` can
remove the marker before the importer has seen the stamp. The stamp then
imports as what is left of it:

| Left on disk | Imported as |
|---|---|
| Media parts with no sidecar | **Failed**, "incomplete media set: parts but no sidecar" |
| A single media archive with no sidecar (the archive was finished; its sidecar wasn't) | **Succeeded** |
| A finished dump and no media file | **Succeeded**, database only |
| Any of these beside an empty (0-byte) checksum sidecar of that kind | **Failed**, "empty checksum sidecar" ([repair it](#a-backup-with-an-empty-or-malformed-checksum-sidecar)) |
| Any of these beside a sidecar of that kind with a malformed line or the wrong files in it | **Failed**, "malformed checksum sidecar" ([repair it](#a-backup-with-an-empty-or-malformed-checksum-sidecar)) |
| Only `.partial` files | No row: prune removed everything the run wrote |

**Run the same `backup.sh` on every host as the app.** The heartbeat loop is
new in v1.10.0. An older copy of the script doesn't keep its files fresh,
so a live run with a phase in which nothing is written for 3 hours (planning a
very large media tree on NFS, or `pg_dump` waiting for a lock) can be recorded
as Interrupted. Clocks that disagree badly can do the same. If that run then
finishes, the row is corrected, as below; if it doesn't, the row stays.

What can go wrong:

| Message | Where | Meaning |
|---|---|---|
| `Backup files dated in the future (<stamps>): kept pending, as if still being written; check the clocks of this node and of the backup directory's file server` | Server log | A file of a held stamp is dated more than 5 minutes ahead of the node's clock. The stamp stays pending until the clocks agree: a clock that is off must not turn a live run into a dead one. |
| `warning: could not look for recent files of <stamp>; keeping its partials` | `backup.sh prune` | `find` failed on `db/` or `media/`. Nothing of that stamp was deleted; the next prune tries again. |
| `warning: could not remove <path>` | `backup.sh prune` | The `.partial` could not be deleted (permissions). The rest went on. |
| `Removing an abandoned backup partial: <name>` | Server log | The start of an in-app backup removed a `.partial`, as above. |
| `Partial sweep skipped db/: it can't be listed (<reason>)` | Server log | That directory's `.partial` files were left for the next in-app backup; the other directory's were still swept. |
| `Partial sweep kept every stamped partial: <error>` | Server log | History could not be read, so no `.partial` named after a stamp was removed. |

### If the run finished after all

A row recorded as Interrupted is looked at again on every import (the same
triggers as above). Once its stamp's files show the run completed, the row is
rewritten, once, with what importing the stamp now would record. That is
usually **Succeeded**: a History row that read Failed "Interrupted: the
backup stopped before it finished and left .partial files behind" changes to
the new outcome, and its log gains the line "Re-evaluated: the stamp's
.partial files are gone and its set is complete". The row's own log, start
time, trigger and cron `keep_days` stay as they were.

The importer rewrites the row only when all of these hold for its stamp:

- no `.partial` file of any kind is left in `db/` or `media/`, and every file
  it listed is still there;
- the newest file is at least 10 minutes old, and not dated in the future;
- every kind the row names as a component (and any kind the stamp's files
  add) has a finished file, and either `manifest.json` covers the stamp and
  says it succeeded, or each kind's set is complete with its checksum sidecar
  beside it: one dump, one media archive, or media parts 1 to N with no gap.

If a checksum sidecar of those kinds is empty or malformed, the row changes to
**Failed**, "empty checksum sidecar" or "malformed checksum sidecar", instead,
whatever `manifest.json` says
([repair it](#a-backup-with-an-empty-or-malformed-checksum-sidecar)).

So a cron `backup.sh all` killed during the media archive, whose media
`.partial` files `backup.sh prune` removed later, stays Interrupted: its row
names media, and there is no finished media file. It is never turned into
"Succeeded, database only".

The row is not rewritten if retention has marked any of its files `pruned`
(on this host or on a destination) since it was recorded, because the
importer's listing may predate that deletion. It is also left alone if
another node already rewrote it. Neither case is counted as a failure.
Nothing changes in the file layout or the schema, and no setting turns it on
or off.

The importer's summary counts each rewrite under `reevaluated`. A rewrite
whose write fails is counted under `failed` and waits out the same backoff as
a failed import ([When an import keeps failing](#when-an-import-keeps-failing)).

<a id="a-backup-with-an-empty-checksum-sidecar"></a>

### A backup with an empty or malformed checksum sidecar

`restore.sh` refuses a backup beside a `.sha256` it can't use, so History shows
a cron-made one as **Failed**, and it doesn't count in the backup status:

| Error | The sidecar |
|---|---|
| "empty checksum sidecar" | has 0 bytes |
| "malformed checksum sidecar" | has a line that isn't `<64 hex digits>  <file name>` (a path before the name, a blank line), or doesn't list exactly the backup's files |

That holds for a dump, a single media archive and a set of parts, and also when
`manifest.json` says the run succeeded. A script that runs
`sha256sum /backups/db/kiln-db-<stamp>.dump` writes the path into every
sidecar: change into the directory first, as in step 2 below.

A backup imported as **Succeeded** is judged again: if its sidecar is empty or
malformed and hasn't changed for 10 minutes, the next import changes the row to
**Failed** and its log says why. Each sidecar is read once after a restart of
the app, then only when it or the files beside it change. One the app can't
read, or over 4 MB, changes nothing. A backup not imported yet, and not named by
`manifest.json`, waits until such a sidecar is 10 minutes old. Admins get the usual failure report when the backup ended less
than 48 hours ago. The backups the app made itself, and those a rescan found on
a destination, are never changed this way.

To repair one:

1. Check that the data is whole. For a dump, `pg_restore --list <dump>` must
   succeed; for a media archive, `gzip -t <file>` on it, or on every part. An
   encrypted (`.age`) file must decrypt first. A new sidecar only records the
   files as they are now, so it can't show that they were damaged earlier.
   If the old sidecar, `manifest.json` or an off-site copy of the sidecar still
   has the backup's checksums, compare with those instead.

   If the sidecar lists a media part that isn't there, the backup is
   incomplete. Get the part back, from an off-site copy for example. Don't write
   a new sidecar without it: the backup would then read **Succeeded** with files
   missing.
2. Write the sidecar anew, in the directory that holds the files:

   ```bash
   cd "$BACKUP_DIR/db"
   sha256sum kiln-db-<stamp>.dump > kiln-db-<stamp>.sha256
   ```

   For media, in `$BACKUP_DIR/media`, list every part:
   `sha256sum kiln-media-<stamp>.part*.tar.gz > kiln-media-<stamp>.sha256`. On
   macOS use `shasum -a 256`.
3. Wait until the sidecar is 10 minutes old, then open the Backups page or run
   `bin/backup rescan`. The row reads **Succeeded** again.

That checks the sidecar's form and file names, not its checksums: nothing reads
the data again. Retention therefore keeps the older good backup, and this one,
until a newer good backup exists. To be sure of a repaired backup, run
`sha256sum -c kiln-db-<stamp>.sha256` beside it, or a restore drill.

The row stays **Failed** while a `.partial` of the backup is there, a file the
row lists is gone, or the sidecar is malformed or doesn't list exactly the files
present. Only its status, error and log change, unless you brought back a part
the import hadn't found: the row then lists that one too, and its files are
recorded as if imported now.

A **missing** sidecar is not an error for a dump or a single archive:
`restore.sh` warns and goes on. So deleting the bad one works for those too,
but leaves nothing to check the file against. A set of parts always needs its
sidecar.

### Backup history (#2217)

**Back up now** is not the only thing the page remembers. Below the status panel,
**History** lists every backup attempt, newest first, 25 to a page. Platform
admins only, like the rest of the page.

1. Open **Backups** (`/editor/backups`) as a platform admin.
2. Scroll to **History**. Each row shows the trigger (**Manual**, **Cron**,
   **Console** or **Scheduled**, the last for a backup an
   [in-app schedule](#schedule-backups-in-the-app) took; **Before Empty
   trash** or **Before deleting a form** for a backup taken before
   [that editor operation](#backups-held-before-an-editor-operation); any
   other value as recorded), a status (`Succeeded`,
   `Failed`, `Running`, `Skipped` or `Canceled`), **Database** and **Media** badges, the
   size, whether it was verified, its destinations (one chip each, with how
   that destination fared; a backup that reached only some is badged
   **Partly off-site**, [above](#when-a-backup-reaches-only-some-destinations)),
   and whether its files are still on this host. A media set written in several parts shows "N parts",
   a link that opens
   [Restore a media set that has several parts](#restore-a-media-set-that-has-several-parts)
   in a new tab.
   A failed, interrupted or canceled run shows **Resume**
   ([above](#media-backups-in-parts-2218)); its tooltip names which of the
   three it is and, for a canceled one, says to wait about two and a half
   minutes after the Cancel. Beside it, a `?` (**About Resume**) says what a
   resume reuses: "Continues from the files already written; each is reused
   only if its checksum still matches. It backs up the files listed when the
   backup first started, so its files can be from different times." A resume
   that was refused after the click shows
   "Resume refused: …" above the row's error. A running in-app one shows **Cancel**
   ([above](#cancel-a-running-backup)) until it is finishing. A succeeded
   backup badged **Partly off-site** or **Not off-site** whose files are on
   disk shows **Re-send**
   ([Re-send a partly off-site backup](#re-send-a-partly-off-site-backup)),
   with a `?` (**About Re-send**) beside it.
3. Use **Previous** / **Next** to page ("Page 1 of 3").
4. To read what a backup's steps recorded, click **View log** on its row
   ([Read and download the log of a backup](#read-and-download-the-log-of-a-backup)).

To open one run's row directly, use `/editor/backups?run=<run id>`, which is
what the Schedule tab's "Last scheduled run" links to: the page that holds the
run opens, scrolled to its row, which is highlighted. It wins over `?page=`,
and paging drops it. An id that isn't a run's opens page 1 with "That backup
isn't in the history."

**Retention markers on the page (#2542).** The page shows which backups the
on-disk markers protect, so you don't need a shell to check:

- A **Recovery point** badge on a row: a `kiln-<stamp>.keep` for that stamp is
  in `db/` or `media/`, so retention keeps every file of that backup
  ([Keep a backup as a recovery point](#keep-a-backup-as-a-recovery-point)).
- A **Last good: Database** or **Last good: Media** badge: that component's
  `kiln-<stamp>.good` names this backup, so `backup.sh prune` keeps that
  component of it ([The last-good marker](#the-last-good-marker)).
- **Last-good marker (kept by backup.sh prune)**, above the list: the stamp each
  component's marker names, or what the page could not find out (table
  below). It is there even when the marked backup is on another page of
  History. It lists only the components this deployment backs up (**Media**
  only when media backups are configured). Should a directory hold more than
  one `.good`, the newest stamp is shown.

| Last-good summary shows | Meaning |
|-------|---------|
| a stamp | That component's `.good` marker names this backup. |
| `none yet` | The directory was listed and holds no `.good`, or it doesn't exist yet. |
| `checking…` | The page's first read of the backup directory hasn't answered yet. |
| `couldn't read this server's backup directory` | `db/` or `media/` exists but can't be listed: its permissions, an I/O error, or a file where the directory should be. Badges from that directory are missing too. |
| `couldn't check in time` | The read of the backup directory didn't answer within 5 seconds ([below](#what-history-reads-from-disk)). |
| `couldn't check` | The read of the backup directory failed outright. |

- A **Kept by a schedule: Database** or **Kept by a schedule: Media** badge:
  that component's `kiln-<stamp>.hold` names this backup, because a
  schedule's **Keep the newest** or **Keep for (days)** holds it, so
  `backup.sh prune` keeps it too ([The hold markers](#the-hold-markers)).
  Hover it for "Kept by backup.sh prune: a schedule's keep settings hold this
  backup (kiln-<stamp>.hold)". Like the other marker badges, it is missing
  while the page's read of the directory is `checking…`, and when that read
  failed or timed out. A backup held before an editor operation has a `.hold`
  too, but shows its hold's badge instead. While the holds can't be read, no
  row shows this badge, since a `.hold` doesn't say which of the two it is
  for.
- A **Before Empty trash: …** or **Before deleting a form: …** badge: the
  [hold before that operation](#what-the-backups-page-shows-of-a-hold) and
  its state. It comes from the database, not the disk, and it stays after the
  hold ends.

The markers are read from this server's `BACKUP_DIR` whenever the page loads
History (opening it, paging, after an action, and on each refresh while a
backup runs); they are never stored. With a backup directory per host,
another server may show different markers. Before #2799 a directory the app
couldn't list read "none yet", a claim about markers it never saw; now it
says so, and the page itself still loads. Check the host with
`ls -ld $BACKUP_DIR/db $BACKUP_DIR/media` as the user the app runs as.

The files column reads, for the backup as a whole:

| Shown | Meaning |
|-------|---------|
| `checking…` | This row's files haven't been read yet: the page has just opened, or you paged to it. |
| `on disk` | Every file is under `BACKUP_DIR`. |
| `pruned (retention)` | The application's own retention removed them. |
| `partly pruned (retention)` | Some parts of a media set are still here, and every part that's gone was removed by the application's own retention. |
| `off-site only` | Gone locally, but a copy reached an off-site destination (`BACKUP_RCLONE_REMOTE` or a stored one). |
| `expired` | `backup.sh prune` on cron removed it. See [Expired, probably expired, missing](#expired-probably-expired-missing). |
| `probably expired` | Most likely removed by `backup.sh prune`, but the `BACKUP_KEEP_DAYS` cron pruned with since isn't known here, so an estimate is used. |
| `missing` | Gone with no recorded reason: deleted by hand, or recorded by another node. |
| `couldn't check` | Its directory or one of its files couldn't be read (permissions, an I/O error, a stale network mount), so nothing is claimed. Also shown on every row when the read of the backup directory failed outright. |
| `couldn't check in time` | The read of the backup directory didn't answer within 5 seconds. |

Presence is judged per artifact, so the dump and the media set of one backup
can differ:

- **Mixed.** When they differ, the row shows one chip per artifact instead,
  for example `Database: pruned (retention)` `Media: on disk`. Retention ages
  a backup's dump and media separately, so this is the usual shape of an
  older backup.
- **A part of a media set is gone.** When some parts are still here and
  others aren't, the set reads `missing` and a chip names them:
  `1 part missing: 02` or `2 parts missing: 02, 05` (hover it for the file
  names). A gone part whose off-site copy succeeded still counts as gone,
  since the set on this disk can't be restored as it is, but it is named in
  a chip of its own: `2 parts missing here, copied off-site: 02, 03`. A set
  can show both chips.
- A row whose state needs explaining (`missing`, `couldn't check`,
  `couldn't check in time`, `expired`, `probably expired`) has a **?** tip
  ("About these files") saying why, with a link to this section (to
  [What History reads from disk](#what-history-reads-from-disk) for
  `couldn't check in time`).

"Missing" is worked out when the page is shown, for the 25 rows in view only; it
is never stored, so a restored file turns back to `on disk`. The reasoning is in [ADR 0033](decisions/0033-backup-history-is-rows-only-the-backup-pipeline-writes-and-the-files-stay-the-truth.md),
and how each state is judged in
[ADR 0072](decisions/0072-backup-presence-is-judged-per-artifact-off-the-page-and-expired-means-crons-prune-would-have-removed-it.md).

**Multi-node.** `BACKUP_DIR` belongs to one host. A run recorded by another node
reads `missing` on this one. That is the node's view, not data loss.

**Verified.** An app-made backup is `Verified` once `pg_restore --list` /
`tar -tzf` passed, the size matches the hash and a SHA-256 was recorded. A
backup picked up from cron's files reads `unverified (imported)`: nothing is
hashed or checked on import (a sidecar's hashes are recorded on the row, not re-checked).
Such a row has a **?** tip ("Made by cron") saying so: run
`scripts/backup.sh verify` on the server to check the newest backup.

**A failed or refused attempt is history too.** A refusal (for example no
`pg_dump` in the image) is a `Skipped` row with the reason, and still leaves
`manifest.json` alone. A backup whose node stopped is requeued or failed
("Interrupted") by the heartbeat within a few minutes
([Several nodes and the backup lock](#several-nodes-and-the-backup-lock)). A
`Running` row the lock no longer holds (a run from before the upgrade, or one
the heartbeat could not reach) reads `Failed` ("Interrupted") once it has been
quiet for 2h15m, measured from the later of its start and its last update.
Failing to write a row never fails the backup itself.

### Expired, probably expired, missing

The app's own retention records what it deletes (`pruned (retention)`).
`backup.sh prune` records nothing, so for a backup cron made (an imported
row), the page works out whether cron's prune would have removed a file that
is gone, by cron's own rules as far as the app can see them. A gone file is
`missing`, not expired, when:

- a `kiln-<stamp>.keep` (a recovery point) for its stamp is in `db/` or
  `media/`, or a `.good` or `.hold` for its stamp is in its own directory:
  prune keeps those, so something else removed it;
- no newer complete backup of the same kind (database or media) is in the
  directory: prune never deletes the newest complete one;
- no prune that ran after it would have removed it (below);
- `db/` or `media/` couldn't be listed, so a marker can't be ruled out.

Otherwise it is `expired`. `backup.sh prune` deletes with the
`BACKUP_KEEP_DAYS` in force when it runs, so a file is judged by the prunes
that ran after its backup, not by today's value (#3113). `backup.sh all`
prunes as its last step and writes that `BACKUP_KEEP_DAYS` into
`manifest.json` as `keep_days`; the importer stores it on the imported row
of that run, when the run succeeded and the manifest is cron's. Age is
counted from the run's finish time, else its start. Then:

- **A later cron run recorded `keep_days`.** The file is `expired` if one of
  those runs finished more than its `keep_days` plus a day after the file's
  backup, so its prune would have removed it. Otherwise it is `missing`.
  Shortening `BACKUP_KEEP_DAYS` takes effect from the next prune; lengthening
  it doesn't bring back what an earlier prune already counted.
- **Later cron runs exist, but none recorded `keep_days`.** The file reads
  `probably expired` once it is older than the latest cron manifest's
  `keep_days` (else the app's `BACKUP_KEEP_DAYS`) plus a day.
- **No imported run is newer than it.** Its age today against the
  `keep_days` in the latest `manifest.json`, when cron wrote it: older than
  that plus a day is `expired`. When the manifest there is the app's own
  (the last backup was an in-app one) or there is none, the app's
  `BACKUP_KEEP_DAYS` stands in, and an old enough file reads
  `probably expired`.

A cron run's `keep_days` is captured only if the app imports it while its
manifest is still the latest one: at the start of each backup, at each
marker sync (every 15 minutes) and whenever History opens. A run whose
manifest the next run overwrote first, a `backup.sh db` or `backup.sh media`
entry (they write no manifest), and every row an older release imported keep no
`keep_days`; the rows they precede are judged by the other cases.

A backup the app made is never `expired`: the app records its own prunes.
If cron's `backup.sh prune` shares a `BACKUP_DIR` with in-app backups and
removes the app's files, those rows read `missing`.

### What History reads from disk

What the page shows from `BACKUP_DIR` (the markers, each row's files, and
whether **Resume** is offered) is read off the page itself, after it
connects, so a backup directory on a network mount that hangs can't freeze
the page, its buttons or its refresh. The status panel (`manifest.json`)
is read the same way; until it answers the page says "Reading this server's
backup status…".

- **One read at a time.** A refresh while a read is still running waits for
  it, then reads once more. A read started before you paged fills in nothing
  on the new page.
- **Until the first read answers**, the rows say `checking…` and the line
  under the last-good summary says "Checking this server's backup
  directory…". **Resume** appears only once a read has answered.
- **A read that doesn't answer within 5 seconds** turns the page to
  `couldn't check in time`, with "This server's backup directory didn't
  answer within 5 seconds, so the files on disk, the markers and Resume
  aren't shown. Reload the page to check again." The status panel reads
  "Couldn't read this server's backup status. Reload the page to try again."
  if it never answered. If the stuck read answers later, the page fills in.
- **A read that fails outright** turns the page to `couldn't check`, with
  "Couldn't check this server's backup directory, so the files on disk, the
  markers and Resume aren't shown. Reload the page to check again." Nothing
  is retried on its own; the next refresh, page change or reload reads again.

The timeout fixes what the page shows, not the stuck read. A file system
call that blocks in the kernel holds one of the VM's dirty I/O scheduler
threads until the mount answers. Because no tab starts a second read while
its first is out, each open Backups tab adds at most one. A host where this
happens has a mount problem to fix; the page only stops hiding it.

The budget is an application setting in milliseconds (default `5000`), not
an environment variable; set it in `config/runtime.exs` of your build:

```elixir
config :kiln_cms, KilnCMSWeb.BackupLive, disk_timeout_ms: 10_000
```

It covers the disk read and the status read alike, and the timeout message
quotes it in whole seconds.

### Cron's backups appear in History

`KilnCMS.Backups.Importer.run/0` turns files cron wrote into rows. It runs when
a platform admin opens the page, at the end of every in-app backup, in every
run of the [last-good marker](#the-last-good-marker) sync (every 15 minutes by
default), and on demand:

```bash
bin/kiln_cms rpc '{:ok, r} = KilnCMS.Backups.Importer.run(); IO.inspect(r)'
# %{deferred: 0, failed: 0, imported: 2, pending: 0, reevaluated: 0, skipped: 0}
```

`bin/backup rescan` does the same after clearing the import backoff, with an
exit code and `--json`
([Import the backups cron made](backup-cli.md#import-the-backups-cron-made)).

It runs on the serving node, as the other commands on this page do; `eval`
starts no Repo, so the read fails and nothing is imported. When the directory
cannot be listed or the history cannot be read, the match fails and `rpc` exits
non-zero. A row that could not be written does not: it is counted in `failed`
and the call still returns `{:ok, _}`, so read `failed` as well. `deferred`
counts stamps whose write failed on an earlier call and that wait out a
backoff before the next try
([When an import keeps failing](#when-an-import-keeps-failing)).
`reevaluated` counts rows recorded as Interrupted that this call rewrote
because their stamp finished after all
([If the run finished after all](#if-the-run-finished-after-all)); a
rewrite whose write failed is in `failed`, and one waiting out its backoff
in `deferred`. It also counts rows whose checksum sidecar was found empty or malformed, or
repaired ([A backup with an empty or malformed checksum sidecar](#a-backup-with-an-empty-or-malformed-checksum-sidecar)).

It scans `$BACKUP_DIR/db` and `$BACKUP_DIR/media` for `kiln-db-<stamp>` and
`kiln-media-<stamp>` files and creates one row per stamp. The parts of one
media set become one artifact. A gap (say `part03` missing) imports the run as
`failed` with "incomplete media set", and a legacy single archive sitting beside
parts of the same stamp is "ambiguous media set", because a restore from either
would silently lack files. Parts with no media sidecar import as `failed`
with "incomplete media set: parts but no sidecar": every part set is written
with one, so parts without it are what a run killed mid-set leaves once its
`.partial` marker went before the importer read the stamp (a manifest calling
them verified does not excuse it). A legacy single archive without a sidecar,
from before checksums, imports as before. Sidecars are not rows; they supply
the per-file SHA-256 shown on an imported row. It is safe to repeat (idempotent
by stamp, never touching a row the application owns), and does not need
`BACKUP_ENABLED` or `pg_dump`. A stamp that `manifest.json` doesn't name is
`pending` in the summary until:

- **with no `.partial` beside it**, its newest file is 10 minutes old; it then
  imports as what it is;
- **with a `.partial` beside it** (of any kind, in `db/` or `media/`), every
  file of the stamp has been unchanged for 3 hours; it then imports as a failed
  "Interrupted" run
  ([When a cron run is killed outright](#when-a-cron-run-is-killed-outright-2478)).
  A file dated more than 5 minutes in the future keeps the stamp pending, with
  a warning. `manifest.json`
only enriches a row whose stamped files it names. Run it as a one-off to see
older backups already on disk.

If cron runs `backup.sh db` and `backup.sh media` as separate entries, their
stamps differ and they show as **two** rows, not one. `backup.sh all` is one.

While History has no rows, it says "No backups have been recorded yet." and
that cron's backups appear there about ten minutes after they finish: that is
the settle window above, so a backup still being written is never recorded
half-done.

### When an import keeps failing

The importer runs often (every History mount, marker sync, backup end and
retention pass), so a stamp whose row can't be written would otherwise be
retried, and warned about, on every one of them. Instead, a failed write puts
that stamp in a backoff:

- The first retry waits 15 minutes; each further failure doubles the wait,
  up to 6 hours. Until then the stamp counts as `deferred` and is neither
  tried nor logged.
- Each real attempt that fails logs one warning, with the cause redacted and
  cut to 300 characters:
  `Couldn't import backup 20261107-031700 (attempt 2): <cause>. Next try after 2026-11-07T04:02:11Z; KilnCMS.Backups.Importer.retry_failed() retries now`
- Each also emits `[:kiln_cms, :backups, :import, :failed]` with
  measurements `%{count: 1}` and metadata `stamp`, `attempt`, `retry_at`
  (a `DateTime`) and `error` (the redacted cause).
- A success clears the stamp's entry, and so does a row for it appearing
  (another node imported it) or its files going.

The backoff is kept per node, in memory, keyed by backup directory and stamp,
and holds at most 500 stamps (the soonest due are dropped first, which only
brings their retry forward). A restart forgets it.

Once you have fixed what made the write fail, retry every deferred stamp at
once on the serving node:

```bash
bin/kiln_cms rpc 'IO.inspect(KilnCMS.Backups.Importer.retry_failed())'
# {:ok, %{deferred: 0, failed: 0, imported: 1, pending: 0, reevaluated: 0, skipped: 0}}
```

`bin/backup rescan` makes the same call, and exits `1` with the code
`import_failed` while a stamp still fails.

`failed: 1` again means the cause is still there; the warning in the log
says what it is. Waiting is also safe: a deferred stamp has no History row,
so retention treats its files as **Unrecorded** (rule 6 of
[What retention deletes and what it keeps](#what-retention-deletes-and-what-it-keeps)) and keeps them until they are older than the component's floor,
as it does for any stamp whose write fails, and the
start of an in-app backup removes a stamp's `.partial` files only once the
stamp has a row. A deferred stamp never makes the importer return
`{:error, _}`, so it doesn't stop retention or the `.partial` sweep for every
other stamp.

### Rescan for backups missing from History

A destination can hold backups this installation has no row for: its own, from
before the server or the database was rebuilt, or another installation's.
**Rescan** finds them and adds them to History (#3838). It only reads the
destinations.

1. Go to **Backups** (`/editor/backups`). You need to be a platform admin.
2. Next to **History**, select **Rescan** and confirm.

You see "Rescan finished: 3 backups were added to history.", any destination
that couldn't be scanned, and any backup that was found and not added, with
the reason. On the server, use
[`bin/backup rescan --destinations`](backup-cli.md#find-backups-on-the-destinations).

> #### An added backup stays {: .warning}
>
> Its History entry can't be removed, and nothing deletes the backup
> automatically, on this server or on any destination. If another installation
> keeps its backups in the same place, all of those are added as well.

Rescan first imports what cron left in this server's backup directory, as
opening the page does. Those backups count in the backup status and age as
before. It then lists `BACKUP_RCLONE_REMOTE` and every stored destination,
disabled ones included. A backup found there is:

* **added** when it is whole, more than 24 hours old and not in History. It
  shows as **Imported** and **unverified (imported)**: nothing was downloaded
  or checked. It doesn't count in the backup status, and it can't be
  downloaded, resumed or re-sent from the page. To restore it, fetch its files
  and use `scripts/restore.sh`. On several destinations with the same file
  names and sizes, it is one entry that names each of them. Two destinations
  can be one place under two names, so that doesn't prove two copies.
* **left alone** when its stamp is already in History, whatever the
  destination holds. An entry is never changed, so a destination that failed
  during the rescan that added a backup isn't added to it later.
* **left for later** when its newest file is less than 24 hours old (another
  server may still be sending the rest) or when this server's own directory
  still has files of it that aren't imported.
* **reported, not added** when files are missing or empty (a checksum sidecar
  too, since `restore.sh` refuses the backup beside an empty one), or when two
  destinations hold copies whose files or sizes differ. The same goes when one
  of the destinations doesn't tell its file sizes. Such copies may be backups
  of two different sites, made in the same second and sent to different
  places, so check both before you delete either.

A destination **can't be scanned** while it holds a file with a backup's name
whose size it doesn't tell, or a link or folder with such a name. Nothing found
only there is added: without that file, half a backup would look like a whole
one. The message names the file. rclone is the exception: it tells when a size
is unknown, so a backup held only there is added, and the unknown sizes count
as 0 bytes. rclone also skips links without saying so.

One rescan adds at most 500 backups, taking the newest of each destination in
turn, and says how many are left. Each destination has 2 minutes and all of
them together 10; one that fails doesn't stop the others. If you close the
page, the rescan carries on. One rescan runs at a time. If the server stops in
the middle, nothing found on a destination is added and no event is recorded;
rescan again.

Each rescan is one `backup_rescanned` event in the
[instance security log](security-events.md#the-instance-log). If the event
can't be written, no backup found on a destination is added.

**Before you copy such a backup back into this server's backup directory**,
create its marker, so cron's `backup.sh prune` can't delete the old files
before the app has marked them (up to 15 minutes):

```bash
touch /var/backups/kiln/db/kiln-20261118-031700.keep
```

Use your own `BACKUP_DIR` and the backup's stamp.

### Secrets in history

Everything stored in a row (errors, log lines, off-site remote, each
destination's name and error) is passed
through `KilnCMS.Backups.Redact`: URL userinfo, `key=value` credentials and
rclone connection-string remotes are replaced with `***`. The status panel's
off-site remote and `manifest.json`'s `offsite` are redacted the same way, and
so, since #2220, is the remote in a backup's `.work/<stamp>/state.json`, which
held it as configured before. A destination's errors are also scrubbed of its
own secret fields. Read
access is the platform admin only. The table is written by the `:backups`
system actor, and by three platform-admin actions: `:cancel` of a running
backup, which sets its status, finish time and error ("Canceled by a
platform admin") and appends a log line saying the same; `:cancel_resume`
of a resume waiting to start; and `:cancel_resend` of a running re-send.
Each logs "a platform admin", never a name. Who canceled is in
the instance security log only (#3029); a run canceled before that names the
admin by email in its log, which erasure does not rewrite. It is purged by
the staging scrub (`backup_runs_purged`).

### Download the files of a backup

A platform admin can download a backup's local files from **History**, one
file at a time (part of #2225). Each download is written to the
[instance security log](security-events.md#the-instance-log) as
`backup_downloaded` before any byte is sent. The reasoning is in
[ADR 0089](decisions/0089-a-platform-admin-downloads-a-local-backup-file-through-a-one-minute-link-and-never-while-the-console-shares-an-origin.md).

Starting point: you are a platform admin, and the backup's files are in this
server's `BACKUP_DIR`.

1. Open **Backups** (`/editor/backups`) and scroll to **History**.
2. On the backup's row, open **Download**. The menu, "Download a file of this
   backup", lists each component (**Database**, **Media**) with every file of
   it that is on this server and not pruned, with its size, and the
   component's **Checksum file** (`kiln-<kind>-<stamp>.sha256`). A media set in
   parts lists each part, with "Parts download one at a time; at most 10
   downloads a minute." A set with parts missing here is labelled
   **Incomplete set**.
3. Click a file. The page says "Your download is starting. The link works for
   one minute.", and the browser saves the file under its own name, for
   example `kiln-db-20261107-031700.dump`. The Backups page stays open. An
   [encrypted backup](#encrypted-backup-files)'s files download still
   encrypted, with `.age` at the end of the name: opening one needs its key.
4. Repeat for each file you need. **Take the checksum file with the parts of a
   media set**: `restore.sh` stops on a `.partNN` set without its sidecar, and
   checks that the sidecar lists exactly the parts present
   ([Restore a media set that has several parts](#restore-a-media-set-that-has-several-parts)).
5. To see who downloaded what, open **Security log → Instance log** and filter
   **Event** on **Backup downloaded**. Each event names the admin, the backup
   run, and the `stamp`, `file`, `kind`, `bytes` and `node` that served it.

What is offered, and what isn't:

- **Local copies only.** The files in this server's `BACKUP_DIR`: each dump,
  archive or media part, and each component's `.sha256` sidecar. Never
  `manifest.json`, a marker, `.work/`, a `.partial` file, or a copy on a
  destination: fetch those with the provider's own tools (`rclone copy`, the
  S3 console, `sftp`, a WebDAV client).
- **Not while a backup is written.** A running backup has no Download menu.
  A backup whose stamp the backup lock holds (a resume or a re-send of it) is
  refused at the click with "This backup is still being written. Download it
  once it has finished.". While the lock can't be read, every click is
  refused with "Whether this backup is still being written couldn't be told.
  Try again in a moment."
- **Not a pruned file.** A file retention marked pruned here is not offered or
  served, even if a file of that name is still on disk. The sidecar goes too
  once every file of its component is pruned.
- **Only files the row names.** The name you click is compared byte for byte
  with the names recorded on the backup's row, never read as a path, and the
  file must be a regular file (a symlink is refused).
- **No archive of a whole set, and no resume.** One file per click. An
  interrupted download starts again from the beginning: there is no HTTP
  `Range` support.

**The link.** A click mints a token, and the browser posts it in a hidden form
to `POST /editor/backups/download`, so it never appears in a URL, the
browser's history or its downloads list, and the request log prints it as
`[FILTERED]`. It works for one minute, and only for the admin who clicked, in
the browser session they clicked from. It is not single-use: a second request
with it in that minute, from that session, is checked again, charged against
the limit and recorded again. A `GET` or `HEAD` of that path answers `405`.

**The limit.** Downloads share the `:export` budget with content-list and
security-log CSV exports: 10 a minute per account, counted on each server. A
media set of many parts therefore downloads in batches of ten. A refusal is
`429` with `retry-after`.

**Refused while the console shares an origin.** With `KILN_CONSOLE_HOST`
unset and more than one organization, a site's
[code injection](code-injection.md#read-this-before-granting-the-role) runs on
the same origin as the console, so a script on any site could ask for a full
dump in a platform admin's browser. Downloads are then off, with Back up now,
Resume, Re-send and most of the Destinations tab: see
[While the console shares an origin](#while-the-console-shares-an-origin).
One note stands in for every Download menu. To get the files meanwhile, copy
them from the server with `scp` or `rsync`.

**Several nodes.** A History row records which backup directory holds its
files (#2539). On another node's page the row shows "These files are in
another server's backup directory; download them on that server." instead of
**Download**. The click (over the page's socket) and the download (a plain
HTTP request) can reach different nodes behind a load balancer: the link
carries the click node's directory id, and a request that reaches a node with
another one answers `409` `other_server`. Give `/editor/backups*` sticky
routing to one node, or share one `BACKUP_DIR` between the nodes. For an
imported or pre-#2539 row, when neither node has a `.kiln-dir-id`, the `409`
can't tell the two apart, and the node that answers serves the file of that
name in its own directory.

**During a rolling deploy.** A node still on the previous release has no
download route, so a request that reaches it answers `404`. Click again. The
token travels in the request body, which an older node's logs filter too.

**When the file changes at the last moment.** The file is checked again right
before it is sent. If it was replaced, removed or swapped for a symlink since
the checks, the answer is `404` and nothing is sent, but the
`backup_downloaded` event has already been written. The server log then has a
warning, "backup download not sent: `<file>` (stamp=`<stamp>`) changed or went
between its checks and the send …; its backup_downloaded event was already
recorded for bytes that were not sent". A sent file logs
`backup download user_id=… stamp=… file=… bytes=…` at info.

**No alert.** `backup_downloaded`, like every instance event but the SFTP host
key one, raises no [security alert](security-alerts.md). The instance log is
where a download shows.

#### What the download answers

A refusal at the click is a flash on the Backups page, and nothing is
recorded. A refusal of the download request itself is a short plain-text page
that ends `error: <code>` (the `429` is the usual rate-limit page instead). It
replaces the Backups page in that tab: go back to it.

| Status | `error` | Meaning |
|---|---|---|
| `403` | `admin_required` | You are not a platform admin now (demoted, or a temporary grant expired, since the click). |
| `403` | `invalid_link` | The link is not one this application made, or was made for another admin or another browser session. Click **Download** again. |
| `403` | `console_shares_origin` | Downloads are off ([While the console shares an origin](#while-the-console-shares-an-origin)). |
| `404` | `not_found` | The file isn't available: not one of the row's, pruned, missing, not a regular file, unreadable, or changed just before sending. One answer for all, so nothing says which files exist. |
| `405` | `method_not_allowed` | A `GET` or `HEAD`. Download from the Backups page. |
| `409` | `other_server` | The request reached a server other than the page's, or the row's files are in another backup directory, or this server's directory id can't be read. |
| `409` | `in_progress` | The backup is still being written, or the backup lock can't be read. |
| `410` | `link_expired` | Older than one minute. Click **Download** again. |
| `429` | | Over 10 downloads and exports a minute. Wait for `retry-after`. |
| `503` | `audit_failed` | The `backup_downloaded` event couldn't be written (or erasure of your account is in progress), so nothing was sent. Try again. |

### While the console shares an origin

With `KILN_CONSOLE_HOST` unset and more than one organization, every
organization's site is served from the same origin as the console, and each
site's [code injection](code-injection.md#read-this-before-granting-the-role)
(its head and footer HTML) runs there. A script in it that runs in a signed-in
platform admin's browser acts with that admin's session. So everything a
browser can ask for that sends a backup somewhere, or changes where one goes,
is refused by the server then:

* on the Backups page: **Download**, **Back up now**, **Resume**,
  **Re-send** and **Rescan**;
* on the Destinations tab: adding, editing, enabling or disabling, **Test**
  (a stored destination's and `BACKUP_RCLONE_REMOTE`'s), **Check host key**,
  **Trust this key**, and adopting another backup directory;
* on the Schedule tab: adding, editing, pausing, resuming and deleting a
  schedule (the schedules already set keep running);
* on the setup page: the schedule presets, adding and testing destinations,
  generating a backup key, and **Back up now** ([Set up backups](#set-up-backups));
* the [instance security log](security-events.md#the-instance-log) page and its CSV download.

These are part of a wider rule: under a shared origin a platform admin's
role authorizes no platform write but a short list of power-reducing ones,
anywhere in the console
([code-injection.md](code-injection.md#what-a-platform-admin-cannot-do-while-the-console-shares-an-origin),
[ADR 0093](decisions/0093-platform-admin-power-writes-only-what-reduces-power-and-reads-no-personal-data-while-the-console-shares-an-origin.md)).

Each page shows one note saying what is off and why. The Backups page's
reads: "Downloads, Back up now, Resume and Re-send are off: the console shares
its address with your organizations' sites (KILN_CONSOLE_HOST is unset and
there is more than one organization), so a site's injected code could use
them. Scheduled backups still run. Set KILN_CONSOLE_HOST, or use bin/backup on
the server." A click on any of these is answered "That's off while the console
shares its address with your organizations' sites. Set KILN_CONSOLE_HOST to
turn it back on." The check happens at the click and again in the server's
own action, so a second organization added while a page is open is enough.
The Backups page also re-checks while it is open: when an organization is
created, and on each refresh during a running backup. The Download menus then
give way to the note without a reload, and come back on the next re-check when
the refusal clears.

It is also on while a server can't tell how many organizations there are (the
count can't be read, or the server hasn't counted yet). The Backups page then
says "…(KILN_CONSOLE_HOST is unset and Kiln can't tell yet how many
organizations there are)…" instead. A single-organization install with
`KILN_CONSOLE_HOST` unset is not affected.

What still works:

* [scheduled backups](#schedule-backups-in-the-app) and the steps of a running
  backup, which run on the server, not in a browser;
* `bin/backup run` and the other [backup commands](backup-cli.md), and a
  release console;
* **Cancel** on a backup, a resume or a re-send;
* deleting a destination and reordering destinations;
* reading the Backups, Destinations and Schedule pages, the setup page, and the Settings tab,
  with the server's paths hidden
  ([below](#paths-hidden-while-the-console-shares-its-address),
  [The Settings tab](#the-settings-tab)).

Canceling and deleting or reordering a destination stay because they only
take something away: none of them sends a backup anywhere, and **Cancel** is
how you stop one that shouldn't run.

To lift it, set `KILN_CONSOLE_HOST` to a host no organization controls
([environment-variables.md](environment-variables.md),
[code-injection.md](code-injection.md)) and restart.

<a id="paths-hidden-while-the-console-shares-its-address"></a>

#### Paths hidden while the console shares its address

Under the same rule, and also while Kiln can't tell yet, the Backups page
names no path on the server (#3781):

* **Directory** and **Media** read "Hidden while the console shares its
  address with several sites" (Media still reads "not archived" when there is
  no media directory), and so does **Off-site**;
* with no backup yet, the note reads "Nothing has written manifest.json in
  the backup directory yet." without the directory;
* the last run's files show their names, not their full paths;
* the rclone warning leaves out the remote;
* the **Last run failed** box, and the error of a run imported from cron,
  read "The error names paths on this server, so it isn't shown while the
  console shares its address with several sites. It is in manifest.json and
  in the server's log." That text is `backup.sh`'s own. An in-app run's
  error is Kiln's, names variables rather than paths, and is still shown.

### The Settings tab

The **Settings** tab (`/editor/backups/settings`, part of #2231) lists the
backup settings this server runs with, so you can check a deployment without
reading its environment or its boot log. Like the other Backups tabs it is
for platform admins only; anyone else is sent to the access-denied page.

1. Open **Backups** (`/editor/backups`) and click **Settings** in the tab
   bar, between **Destinations** and **Log**.
2. Read the rows. Each one shows a plain label (for example **Keep local
   backups for**), the variable behind it (`BACKUP_KEEP_DAYS`), its value as
   this node uses it (**14 days**), and a badge saying where that value came
   from:
   - **Environment**: the variable is set, and its value was used.
   - **Not set in the environment**: the variable is unset or blank, so the
     value is the default, or one another config file set (a project's
     `config/prod.exs`, say). It does not mean the value equals the default.
   - **Your value was refused, default used**: the variable is set to
     something Kiln refused at boot (`BACKUP_KEEP_DAYS=0`, say), so the
     default applies. The boot log has the warning that names the problem.
3. Below the rows, **Backup emails** shows your own choice of
   backup emails (**Failures only**, **Every run** or **Off**; see *Choose
   which backups you are emailed about* above), with **Change it in your
   settings** when your settings page offers that choice.

The rows are `BACKUP_ENABLED`, `BACKUP_DIR`, `BACKUP_KEEP_DAYS`,
`BACKUP_STALE_AFTER_HOURS`, `BACKUP_MEDIA_PART_MB`, `BACKUP_MEDIA_EXCLUDE`
(**Nothing** when no pattern is set), `BACKUP_LOCK_WAIT_SECONDS`,
`BACKUP_FREE_SPACE_CHECK`, `BACKUP_RCLONE_REMOTE`,
`BACKUP_RCLONE_REMOTE_PRUNE`, `BACKUP_BEFORE_MIGRATE`,
`BACKUP_BEFORE_MIGRATE_REUSE_MINUTES`, `BACKUP_BEFORE_MIGRATE_TIMEOUT_MINUTES`,
`BACKUP_BEFORE_EMPTY_TRASH`, `BACKUP_BEFORE_EMPTY_TRASH_REUSE_MINUTES`,
`BACKUP_BEFORE_DELETE_FORM`, `BACKUP_BEFORE_DELETE_FORM_REUSE_MINUTES`,
`BACKUP_BEFORE_ALLOW_FAILURE` (**Never** when no operation is let
through), `BACKUP_ENCRYPTION_KEY` and `BACKUP_ENCRYPTION_RECIPIENT` (**Set**
or **Not set**, with key ids but never a key; see
[Encrypting backups](#encrypting-backups)). Each is described in
[environment-variables.md](environment-variables.md#in-app-backups-484),
which **All backup variables** at the top of the tab opens.

**Back up before migrations**, **Back up before Empty trash** and **Back up
before deleting a form with submissions** show their variables' own values
(`BACKUP_BEFORE_MIGRATE`, `BACKUP_BEFORE_EMPTY_TRASH`,
`BACKUP_BEFORE_DELETE_FORM`). With **In-app backups** off
(`BACKUP_ENABLED=false`) none of those backups is taken either, so a row that
reads **On** then carries the note **Off while in-app backups are off** beside
it (#3780). Turn `BACKUP_ENABLED` back on (or unset it) and restart to bring
those backups back.

What the tab never shows:

* `BACKUP_RCLONE_REMOTE`'s value. A remote can carry credentials, so the row
  says only **Set** or **Not set**, with a link to the **Destinations** tab.
* `BACKUP_DATABASE_URL`. It has no row.
* A refused value's text. The row says only that it was refused and the
  default used.

While the console shares an origin (`KILN_CONSOLE_HOST` unset and more than
one organization, see [above](#while-the-console-shares-an-origin)), the tab
shows the same note as the other pages, adding "The backup directory and the
media exclusion patterns are hidden too.", and the `BACKUP_DIR` and
`BACKUP_MEDIA_EXCLUDE` rows read **Hidden**. Both are paths on the server.
The check is made again each time the page is opened or patched, so a second
organization created while it is open hides them at the next visit. The
History tab hides the same paths
([above](#paths-hidden-while-the-console-shares-its-address)).

The tab is read-only. The settings are environment variables: to change
one, set it on the server (on every node) and restart. The tab shows what
the node that served the page read at its boot.

In development and test, every row reads **Not set in the environment**:
Kiln records where each value came from only when it reads the production
environment (`config/runtime/prod/backups.exs`).

### Encrypting backups

With a key or a recipient set, every new backup is encrypted when it is
written (#3824). Kiln writes each file as a standard
[age](https://age-encryption.org) file, to age's post-quantum recipient
type (ML-KEM-768 + X25519), so a backup can be restored on any machine
with `age` 1.3 or later, without Kiln. The format, the two modes and why
are in
[ADR 0112](decisions/0112-backups-are-encrypted-as-age-files-to-post-quantum-recipients-and-only-the-ml-kem-key-expansion-is-kilns-own-code.md).

What is encrypted, once `BACKUP_ENCRYPTION_KEY_FILE` (or
`BACKUP_ENCRYPTION_KEY`) or `BACKUP_ENCRYPTION_RECIPIENT` (or its `_FILE`)
is set:

- the database dump and every media part of an in-app backup: **Back up
  now**, a schedule, a backup started from a release console, and the
  backup taken before an editor operation;
- the dump of the [backup before release migrations](#backups-before-risky-operations-2228);
- the dump and media parts of `scripts/backup.sh db`, `media` and `all`,
  when the same variables are set in the environment it runs in.

Each file is its plaintext name with `.age` added:
`db/kiln-db-<stamp>.dump.age`,
`media/kiln-media-<stamp>.part01.tar.gz.age`. The checksum sidecars keep
their names, and their lines and the manifest's `sha256` are of the
encrypted bytes. Each manifest entry adds `"encrypted": true` and the
`key_ids` of every key the file was encrypted to
([Encrypted backup files](#encrypted-backup-files)). The off-site copy and
every destination get the `.age` files, with their sidecars.

Every key or recipient set gets every file: any one of their keys
decrypts it. With none set, nothing changes: backups are written as
before, in plaintext, under the same names. Backups taken before you set
it stay plaintext and keep restoring as before; nothing re-encrypts them.

**Losing the key loses every backup encrypted to it.** Nothing in Kiln can
recover it. Keep a copy somewhere that does not depend on this server.

There are two modes:

- **Key mode** (`BACKUP_ENCRYPTION_KEY_FILE`): the server holds the key, so
  it encrypts to it and can also decrypt its own backups to verify and
  restore them. `bin/backup verify` and `bin/backup preflight` decrypt with
  this key, and so do `scripts/backup.sh verify` and `scripts/restore.sh`
  when it is set in their environment. If the server is compromised, so are
  the backups it can read.
- **Recipient mode** (`BACKUP_ENCRYPTION_RECIPIENT`): the server holds only
  a public recipient. It can encrypt and never decrypt. A compromised
  server can't read its old backups. Restoring needs the key, from wherever
  you keep it, and so does checking what is inside a backup: without it,
  `bin/backup verify` checks only the encrypted files' checksums, and
  `bin/backup preflight` blocks. Give them the key for one run with
  `--identity-file` ([below](#check-an-encrypted-backup-before-you-restore-it)).

Which to choose depends on what matters most:

| Priority | Set on the server | What you give up |
|---|---|---|
| **Maximum security (recommended)** | Only the public recipient of a key you keep offline (recipient mode) | The server can't check what is inside its own backups, or restore them, without the offline key. |
| **Operational simplicity** | A key, plus the public recipient of a second, offline key (key mode). Every backup goes to both, and either key restores it. | Whoever takes over the server can read every backup encrypted to its key, old ones included. |

Kiln recommends the first, and the setup page leads with it. That is Kiln's
own design decision, security before convenience
([ADR 0112](decisions/0112-backups-are-encrypted-as-age-files-to-post-quantum-recipients-and-only-the-ml-kem-key-expansion-is-kilns-own-code.md),
decision 3).

**What it costs is verification.** With only the public recipient, the server
still checks a dump with `pg_restore --list` before it encrypts it, and
`bin/backup verify` still checks the encrypted files' checksums. Neither
shows that a finished backup decrypts, or that you hold the right key. Only
a check with the offline key does, and nothing on the server reminds you to
run one. If you won't do that regularly, a key on the server may suit you
better.

With the public recipient only, also:

- **Keep a second copy of the offline key,** in another secure place. It is
  the only key that opens these backups.
- **Keep an off-site copy the server can't delete.** Encryption hides a
  backup's contents; it doesn't stop a compromised server deleting the
  copies it can reach. Use storage with versioning or a retention lock, and
  control who can delete there separately from the server
  ([A ransomware-resistant setup](#a-ransomware-resistant-setup)).
- **Check backups on a separate machine** that has the offline key, not on
  the server: `scripts/restore.sh` with `RESTORE_IDENTITY_FILE` restores one
  there ([Restoring an encrypted backup](#restoring-an-encrypted-backup)).
  Do it regularly, as the [restore drill](#restore-drill-quarterly).

Neither choice protects live data on a compromised server, or the backups it
makes from then on: it could write them wrongly, or not at all.

A backup goes to at most 16 keys: the recipients given, each counted once,
plus the server key's own in key mode. More stops the boot (and
`scripts/backup.sh`), since a backup records at most 16 key ids.

To start, a platform admin can open the **Encryption** step of the setup page
(`/editor/backups/setup?step=encryption`), which makes or checks a key and
shows the lines to set
([below](#make-a-backup-key-on-the-setup-page)). Encryption itself is set
only through the environment variables: the page stores nothing. Without the
page, follow [Turn encryption on](#turn-encryption-on).

<a id="before-you-turn-encryption-on"></a>

#### Before you turn encryption on

- **Every node runs this release.** A node on an older release ignores the
  setting: a backup it starts, or resumes, is written in plaintext. It can't
  run a step of a backup a newer node started encrypted (those steps are
  queued under names older releases refuse; it gives them back and in the
  end cancels them, writing nothing), so an encrypted backup is never
  finished in plaintext. Upgrade every node, then set the variables, and
  don't resume an encrypted backup from an older node.
  If you may have to go back, read
  [Roll back to a release that writes plaintext backups](#roll-back-to-a-release-that-writes-plaintext-backups)
  first.
- **Every host that runs `scripts/backup.sh` has `age` 1.3 or later and
  `age-keygen` on `PATH`**, installed as in step 1 of
  [Restoring an encrypted backup](#restoring-an-encrypted-backup). With a
  variable set and no such `age`, the script stops before it dumps
  anything. The app doesn't use `age`: it encrypts in its own VM, which
  needs ML-KEM-768 (OTP built against OpenSSL 3.5 or later, as in the
  release image), and a node without it doesn't boot with a variable set.
- **The backup directory has room for a second copy.** The dump is written
  in plaintext first, checked with `pg_restore --list`, then encrypted into
  a second file, and only then is the plaintext removed. So the free-space
  check before a dump asks for about twice its estimate. Media parts are
  encrypted one at a time: a media backup needs room for the set plus its
  largest part. `pg_dump` writes a file rather than straight into the
  encryption because a dump written to a pipe has no data offsets, and
  `pg_restore -j` could then not restore it in parallel. The plaintext file
  is readable by its owner only from the moment it is created.
- **Encrypting takes time on top of the dump.** On an Apple-silicon Mac it
  ran at about 344 MiB/s for a 1 GiB file; measure on your own hardware
  with a **Back up now**. Before migrations, encrypting counts against the
  same `BACKUP_BEFORE_MIGRATE_TIMEOUT_MINUTES` as the dump.

<a id="make-a-backup-key-on-the-setup-page"></a>

#### Make a backup key on the setup page

Starting point: you are a platform admin, you can set environment variables
on every node, and you have read
[Before you turn encryption on](#before-you-turn-encryption-on).

1. Open `/editor/backups/setup?step=encryption`. The **Set up backups**
   button on the Backups tab leads to the same page, but shows only while
   nothing is backed up; there, click the **Encryption** step.
2. Make a key, in one of two ways:
   - **Generate the key offline (recommended).** On a machine that never
     touches the server, with `age` 1.3 or later:

     ```sh
     age-keygen -pq -o backup.key
     ```

     It prints `Public key: age1pq1…`. Keep `backup.key` there, and paste
     only the `age1pq1…` part, the recipient, into **Check a recipient**.
     The secret never reaches the server.
   - **Generate a key here.** The key goes through the server's memory and
     your browser, so a server already compromised at that moment could
     keep a copy. Click **Download the key file** (it saves
     `kiln-backup-<short id>.key`, the file `age-keygen -pq` would write) or
     **Copy**. Kiln doesn't keep the key and can't show it again: reloading,
     leaving the page or losing the connection before you continue loses it.
     Move the file somewhere safe, away from this server, and clear what is
     left in your Downloads folder and clipboard. Tick **I saved the key
     somewhere other than this server** and click **Continue**. The key
     leaves the page; its recipient stays.
3. **Next: set it on every node** appears, with the key's short id, the
   recipient and the lines to set. For recipient mode, save the recipient in
   a file on every node and set:

   ```sh
   BACKUP_ENCRYPTION_RECIPIENT_FILE=/etc/kiln/backup.recipient
   ```

   A recipient is about 1,950 characters, so a file is easier than
   `BACKUP_ENCRYPTION_RECIPIENT`. Set one of the two, never both: with both,
   the server doesn't start. For key mode, or both modes together, follow
   steps 2 and 3 of [Turn encryption on](#turn-encryption-on).
4. Set the same variable on cron's line if cron runs `scripts/backup.sh`.
   Those backups stay plaintext without it, whatever the app does.
5. Restart every node and open the step again. It reads **Done**, with the
   key's short id. Then check a backup, as in steps 6 and 7 of
   [Turn encryption on](#turn-encryption-on).

With encryption already on, the same step makes the new key for a rotation
(**Generate a new key (rotation)**), and its instructions follow the mode the
node is in
([Change a backup encryption key](#change-a-backup-encryption-key)).

| Message | Meaning |
|---|---|
| "This server's OpenSSL has no ML-KEM-768, so it can't encrypt backups: …" | A key or recipient set here would stop the node booting, so the page offers no **Generate a key here**. **Check a recipient** still checks one, and says not to set it yet. Run a release built against OpenSSL 3.5 or later. |
| "Tick the box once the key is saved somewhere other than this server." | **Continue** was clicked without the tick. The key is still shown. Generating again shows a different key, with its own box to tick. |
| "That is a secret key, not a recipient. …" | An `AGE-SECRET-KEY-…` was pasted into **Check a recipient**. The page doesn't show or keep it, but it has reached the server: make a new key and don't use that one. |
| "That isn't a post-quantum recipient: it should start with age1pq1." | A classical `age1…` recipient, made without `-pq`. |
| "That recipient has the wrong length: it may be cut short.", or "That isn't a recipient: check it was copied whole, from age1pq1 to the end." | Part of it is missing or mistyped. Copy it again. |
| "Paste one recipient at a time." | The box checks one. The variable itself takes several. |
| "Your browser did not allow copying. The text is selected: …" | The browser refused the clipboard. Press Ctrl+C (⌘C on a Mac), or download the file. |

<a id="turn-encryption-on"></a>

#### Turn encryption on

Starting point: every node runs this release, and you are a platform admin
with shell access to each server.

1. Install `age` 1.3 or later on a machine you trust (not the server), and
   make an offline key:

   ```sh
   age-keygen -pq -o offline-backup-key.txt
   age-keygen -y offline-backup-key.txt     # prints its age1pq1… recipient
   ```

   Store `offline-backup-key.txt` the way you store other recovery secrets.
   Keep a second copy in another secure place.
2. Save its `age1pq1…` recipient in a file on every node, and point
   `BACKUP_ENCRYPTION_RECIPIENT_FILE` at it. For recipient mode, the
   recommended choice, that is all the server needs.
3. Only for key mode: make a second key the same way for the server, put the
   file on the server readable only by the user Kiln runs as, and point
   `BACKUP_ENCRYPTION_KEY_FILE` at it, on every node, beside the recipient.
   Prefer the `_FILE` form to `BACKUP_ENCRYPTION_KEY`, so the key stays out
   of the process environment.
4. If cron runs `scripts/backup.sh`, set the same variables on its line,
   and check that the user it runs as can read the files. Cron's
   backups stay plaintext without them, while the app's are encrypted:

   ```cron
   17 3 * * * kiln  DATABASE_URL=postgres://…/kiln_prod \
     MEDIA_DIR=/data/kiln/uploads \
     BACKUP_DIR=/var/backups/kiln \
     BACKUP_RCLONE_REMOTE=r2:kiln-backups \
     BACKUP_ENCRYPTION_RECIPIENT_FILE=/etc/kiln/backup.recipient \
     /opt/kiln_cms/scripts/backup.sh all >> /var/log/kiln-backup.log 2>&1
   ```

   For key mode, add `BACKUP_ENCRYPTION_KEY_FILE=…` too. Its next run logs
   `==> Encrypting this backup with age to 1 recipient(s)` before the dump
   (2 in key mode with an offline recipient).
5. Restart every node, then open **Backups → Settings**. **Encryption
   recipients (encrypt only)** reads **Set**, and in key mode **Encryption
   key (can restore)** does too, with each key's short id (a public
   fingerprint) and the note **Applied to new backups**. The page never
   shows a key.
6. On **Backups**, click **Back up now**, then **View log** on its row. The
   log's first lines include
   `Encrypting this backup's files to 1 key(s): 3f1c0a9e5b7d2c44`, the
   short id **Settings** shows (two in key mode with an offline recipient). When it has finished, `BACKUP_DIR/db`
   holds `kiln-db-<stamp>.dump.age` beside `kiln-db-<stamp>.sha256`.
7. Check that the backup decrypts. In recipient mode, copy it to a separate
   machine that has the offline key and restore it there, so the key never
   reaches the server
   ([Restoring an encrypted backup](#restoring-an-encrypted-backup)). In key
   mode, run `bin/backup verify <stamp>`
   ([Check an encrypted backup before you restore it](#check-an-encrypted-backup-before-you-restore-it)).
   Each encrypted file gets an `ok decrypt` line there.

A backup that is already running when you change the setting keeps what it
started with. One that stopped part way and is resumed after the change is
refused (below): start a fresh backup instead.

<a id="change-a-backup-encryption-key"></a>

#### Change a backup encryption key

Change the server's key when someone who could read it leaves, when it may
have leaked, or on whatever schedule your policy sets. Kiln never re-encrypts
a backup, so **each old backup still needs the key it was encrypted to**.

Starting point: encryption is on, no backup is running, and none is waiting
to be resumed (a resume after the change is refused).

1. On a machine you trust, make the new key:

   ```bash
   age-keygen -pq -o backup-key-2027.txt
   ```

   The setup page's **Encryption** step can make one too
   ([Make a backup key on the setup page](#make-a-backup-key-on-the-setup-page)).

2. Store the old key with your recovery secrets if it isn't there already,
   labeled with the dates it was in use. Keep it until the last backup
   encrypted to it is gone, off-site copies included.
3. Put the new key on every node **as a new file** beside the old one,
   readable only by the user Kiln runs as, and point
   `BACKUP_ENCRYPTION_KEY_FILE` at it. Don't overwrite the old file: the app
   reads its key at boot, so until the restart it would go on encrypting to
   the old key while the file already held the new one. Adding a new recipient
   beside the old key rotates nothing: every new backup still goes to the old
   key as well.
4. Change cron's line the same way. `scripts/backup.sh` reads the variable on
   every run, so its next backup uses the new key.
5. Restart every node, then open **Backups → Settings**. **Encryption key
   (can restore)** shows a new short id.
6. Click **Back up now**, then check the new backup:

   ```bash
   bin/backup verify <new stamp>
   ```

   Its `decrypt` line names the new short id. An older backup now fails with
   `wrong_key` unless you name the key it needs:

   ```bash
   bin/backup verify <old stamp> --identity-file /root/backup-key-2026.txt
   ```

7. Remove the old key file from the server. To restore an older backup, give
   the old key in `RESTORE_IDENTITY_FILE`
   ([Restoring an encrypted backup](#restoring-an-encrypted-backup)).

**To change an offline key,** make a new one the same way, put its
`age1pq1…` recipient in `BACKUP_ENCRYPTION_RECIPIENT` in place of the old one
on every node and in cron's line, and restart. In a routine change the old
recipient may stay listed beside the new one for a while; if the old key may
have leaked, remove it at once.
The old offline key still opens the backups made while it was listed.

**If a key leaked,** changing it protects new backups only. Whoever has the
old key can read every copy they can reach of a backup encrypted to it. Take
a new backup, check it, then delete the old backups everywhere they were
sent, and change the credentials of the places that held them
([Backup destination keys](secrets-rotation.md#backup-destination-keys)).

**To turn encryption off,** unset the variables on every node and on cron's
line, and restart. New backups are plaintext; keep the keys while any
encrypted backup is left.

<a id="roll-back-to-a-release-that-writes-plaintext-backups"></a>

#### Roll back to a release that writes plaintext backups

No migration is involved, but 1.17 and earlier **ignore the setting**: with
the variables still set, the older app writes plaintext backups and sends
them to your destinations. No warning or email says so; on 1.17, only
**Backups → Settings** does ("Not applied to backups yet").

1. Before you roll back, let a running backup finish, or
   [cancel it](#cancel-a-running-backup). The older release refuses to run
   the rest of one left running: other backups wait about an hour for it, and
   its History row then reads `Failed` in the end. Nothing is written in
   plaintext for it.
2. If a plaintext copy must not leave the server, pause the
   [in-app schedules](#schedule-backups-in-the-app) and back up with cron
   until you are on this release again. The host's `scripts/backup.sh` is its
   own copy: this release's keeps encrypting whichever release the app runs,
   as long as its line has the variables.
3. Don't click **Resume** on an encrypted backup from the older release: it
   would rebuild the dump and media in plaintext beside the `.age` files.
   Start a fresh backup, or resume after you upgrade again.

The encrypted backups you have stay restorable: `scripts/restore.sh` and
`bin/backup verify` of 1.17 decrypt them as this release's do. 1.16 only
recognises them, so there use this release's `restore.sh`, or
[decrypt by hand](#restoring-an-encrypted-backup).

<a id="when-encryption-stops-a-backup"></a>

#### When encryption stops a backup

A backup that was asked to be encrypted is never written in plaintext
instead. Every refusal names the variable, never its value.

**The server refuses to start** after you set a variable, and the boot log
says why (a `_FILE` variable's path is shown when it is an absolute path):

- a value that is not a post-quantum age key (a typo, a cut-off key, or a
  classical `AGE-SECRET-KEY-1…` / `age1…` key);
- a file it can't read;
- a variable set together with its `_FILE` twin;
- more than 16 keys in all: "BACKUP_ENCRYPTION_RECIPIENT gives 17
  recipients (with the key's own, from BACKUP_ENCRYPTION_KEY_FILE); at most
  16 are allowed. Backups are not written in plaintext instead; remove
  some.";
- a release whose crypto library has no ML-KEM-768 (built against OpenSSL
  older than 3.5).

Fix or unset the variable and restart. The variables are in
[environment-variables.md](environment-variables.md#in-app-backups-484).

**An in-app backup fails.** Its row in **History** and its log say which:

| Message | Meaning |
|---|---|
| `BACKUP_ENCRYPTION_KEY_FILE is set, but this node's crypto library has no ML-KEM-768, which backup encryption needs. …` | The node that started the backup can't encrypt. It failed at its start, before anything was written. Run a release built against OpenSSL 3.5 or later. |
| `… is set, but its recipients can't be read back. Restart the server. …` | The node's encryption setting couldn't be read when the backup started. Restart the node. |
| `Could not encrypt kiln-db-<stamp>.dump (…). It was not kept in plaintext instead.` | Encrypting a file failed (the disk filled, say). The step is not retried, and neither the plaintext nor the partial encrypted file is left. Fix the cause and start a fresh backup. |
| `Resume refused: backup encryption (BACKUP_ENCRYPTION_RECIPIENT, BACKUP_ENCRYPTION_KEY) is set differently from when it started, …` | The backup started with another setting (on, off or other keys), and one backup can't mix encrypted and plaintext files, or keys. Nothing under its stamp was touched. Start a fresh backup. |
| `Resume refused: its work state's record of what it is encrypted to can't be read. …` | The backup's `.work/<stamp>/state.json` was changed or damaged. Start a fresh backup. |

**The backup before migrations fails**, and the boot stops before any
migration has run ([When the pre-migrate backup goes wrong](#when-the-pre-migrate-backup-goes-wrong)),
with one of the sentences above, or
"Encrypting the dump did not finish within
BACKUP_BEFORE_MIGRATE_TIMEOUT_MINUTES (60 min) and was stopped. It was
not kept in plaintext instead." Raise the timeout, or take the backup
yourself before the deploy. A dump reused for it
([take the backup yourself](#take-the-backup-yourself-right-before-a-deploy))
must match the setting: a recent plaintext dump is not reused once
encryption is on, nor an encrypted one once it is off or goes to other
keys.

**`scripts/backup.sh` stops** before it dumps anything, unless the message
says otherwise:

| Message (abridged) | Meaning |
|---|---|
| `BACKUP_ENCRYPTION_KEY_FILE is set, so backups are encrypted, but age is not installed: it needs age 1.3 or later and age-keygen on PATH …` | Install `age` (step 1 of [Restoring an encrypted backup](#restoring-an-encrypted-backup)). |
| `this age (…) cannot read post-quantum keys: encrypting backups needs age 1.3 or later …` | The `age` first on `PATH` is too old, typically the distribution's package. |
| `Set BACKUP_ENCRYPTION_RECIPIENT or BACKUP_ENCRYPTION_RECIPIENT_FILE, not both; both are set`, or `both BACKUP_ENCRYPTION_KEY and BACKUP_ENCRYPTION_KEY_FILE are set: unset one` | Unset one of the two. |
| `BACKUP_ENCRYPTION_RECIPIENT_FILE does not name a readable file` (or `BACKUP_ENCRYPTION_KEY_FILE …`) | The path is wrong, or cron's user can't read it. |
| `BACKUP_ENCRYPTION_RECIPIENT is not a list of age post-quantum recipients (age1pq1…): …` | A recipient is mistyped, cut off, or a classical `age1…` one. The same for the key reads `… is not an age post-quantum identity (AGE-SECRET-KEY-PQ-1…): …`. |
| `BACKUP_ENCRYPTION_RECIPIENT gives 17 different recipients …; backups go to at most 16` | Remove some. |
| `could not encrypt the dump with age — this backup did NOT succeed, and nothing was kept in plaintext` | `age` failed after the dump (a full disk, say); the same for a media part. The run fails. |

### Encrypted backup files

How every part of Kiln that reads backup files treats an encrypted one,
whether Kiln wrote it ([above](#encrypting-backups)) or you encrypted a
copy by hand with `age`. `scripts/restore.sh`, `scripts/backup.sh verify`,
`bin/backup verify` and `bin/backup preflight` decrypt it.

**Names.** An encrypted file is the plaintext name with `.age` added:

| Plaintext | Encrypted |
|---|---|
| `db/kiln-db-<stamp>.dump` | `db/kiln-db-<stamp>.dump.age` |
| `media/kiln-media-<stamp>.tar.gz` | `media/kiln-media-<stamp>.tar.gz.age` |
| `media/kiln-media-<stamp>.part01.tar.gz` | `media/kiln-media-<stamp>.part01.tar.gz.age` |

A file being written ends `.age.partial` (or `.age.<job>-<attempt>.partial`
for an in-app step). The checksum sidecars keep their names
(`kiln-db-<stamp>.sha256`); their lines list the `.age` files, and the
checksums are of the encrypted bytes. No other placement of `.age` is a
backup file name.

**The manifest.** An entry for an encrypted file carries `"encrypted": true`
and `"key_ids"`, the full `sha256:…` ids of the keys it was encrypted to
(the short ids **Backups → Settings** shows are their first 16 hex digits).
A plaintext entry carries neither. A `.age` path is read as encrypted even
when its entry doesn't say so, and a plaintext path is never read as
encrypted, whatever its entry says.

**History.** An imported `.age` file is recorded as encrypted. Without a
manifest entry its key ids aren't known, and none are shown.

**Verify.** `bin/backup verify`
([Verify a backup](backup-cli.md#verify-a-backup)) checks an encrypted
file's checksum, size and sidecar as usual, then decrypts it when it has a
key: `--identity-file`, or the node's own key in key mode
([Check an encrypted backup before you restore it](#check-an-encrypted-backup-before-you-restore-it)).
Without one, it doesn't list an encrypted dump: its `pg_restore` check is
skipped with the code `encrypted` and the hint "pass --identity-file <key
file> to decrypt it", and that is not a failure.

`scripts/backup.sh verify` decrypts when it has the key:

- **With the key** (`BACKUP_ENCRYPTION_KEY_FILE` or `BACKUP_ENCRYPTION_KEY`
  set in its environment, as on a key-mode server), it decrypts the newest
  dump once into nothing, which authenticates every byte of it, then
  decrypts it again straight into `pg_restore --list`. Each media part is
  checked the same way, through `tar -tzf`. Then it checks the sidecar as it
  does for a plaintext backup. It prints
  `dump: ok (decrypted with the key from BACKUP_ENCRYPTION_KEY_FILE)`, and
  the same line for `media`. Nothing decrypted is written to disk. It needs
  `age` 1.3 or later on the host. A wrong key or a damaged file fails with
  the same `could not decrypt <file>: …` messages `restore.sh` gives
  ([Restoring an encrypted backup](#restoring-an-encrypted-backup)), without
  the "nothing was restored" ending. A missing `age` fails with
  `BACKUP_ENCRYPTION_KEY_FILE is set, so verify decrypts, but age is not installed: …`
  (or `BACKUP_ENCRYPTION_KEY is set, …`), and an old one with
  `this age (…) cannot read post-quantum keys: verify needs age 1.3 or later`.
  Setting both variables, or a `BACKUP_ENCRYPTION_KEY_FILE` that names no
  readable file, fails `verify` as soon as the backup directory holds any
  encrypted dump or media file, even an older one than the backup it
  checks; a directory of plaintext backups only is verified as before.
- **Without a key** (recipient mode, or a host that holds none), it checks
  the sidecar only, and prints
  `dump: encrypted (age), and this host has no key (BACKUP_ENCRYPTION_KEY_FILE): checksum only`.
  An encrypted dump or media set with no sidecar then fails, since the
  sidecar is the only thing it can check.

**Retention and pruning.** An encrypted file belongs to its stamp's backup
like the plaintext file would: the in-app retention and `scripts/backup.sh
prune` age it, keep it and delete it on exactly the same rules, and clean
up its abandoned `.partial` files the same way. A stamp can hold
both a plaintext and an `.age` copy of a backup (a `.dump` beside a
`.dump.age`, say, when you encrypt a copy yourself). Retention judges each
copy on its own: the backup counts as complete when either copy is whole,
so an extra copy never costs it the "newest complete backup" place that
keeps it from being deleted, and both copies are kept or deleted together.
A part set split across the two (part 01 plain, part 02 `.age`) is two
partial copies, not one whole set. History still imports such a stamp as
failed: "ambiguous db backup: both encrypted (.age) and plaintext files".
On a destination,
retention deletes only the files that match what the backup's run sent:
an `.age` file beside a plaintext backup Kiln sent there (your own
encrypted copy, say) is left alone.

> **Upgrading.** Before v1.16.0, a `.age` file in the backup
> directory was a stray to Kiln and to the cron prune. If you keep your own
> `age`-encrypted copies there under these names, the prune now treats each
> one as part of its stamp's backup, and deletes it with that backup when
> it ages out. The plaintext backup beside it keeps its protection: a
> backup counts as complete when either copy is whole, in the app, in
> `scripts/backup.sh prune` and on a destination. `scripts/restore.sh
> media` refuses a media set with `.age` twins beside it, and
> `scripts/backup.sh verify` fails when the newest stamp holds both. Keep
> such copies elsewhere, or under another name.

**Restoring.** There is no restore in the app. Of the restore tools:

- The restore preflight (`bin/backup preflight`) checks an encrypted
  component when it has a key, as `bin/backup verify` does, and blocks it
  (`encrypted`) when it has none
  ([Check an encrypted backup before you restore it](#check-an-encrypted-backup-before-you-restore-it)).
- `scripts/restore.sh db`, `drill` and `media` decrypt a `.age` file with a
  key you give them, as the next section describes. With no key set, they
  refuse it before they read or change anything, as before: they check it
  against its sidecar if there is one, then say how to give a key, and print
  the `age -d` command that decrypts it by hand.

Backups written before encryption stay plaintext, and keep restoring as
before. Nothing re-encrypts them.

### Check an encrypted backup before you restore it

`bin/backup verify` and `bin/backup preflight` decrypt an encrypted backup
in the release's own VM, with Kiln's implementation of age, so they don't
need `age` on the host. They need what a node with an encryption setting
needs to boot: an OTP built against OpenSSL 3.5 or later, which has
ML-KEM-768. The release image has it.

The key is, in this order:

1. **`--identity-file PATH`**, the absolute path of an age post-quantum key
   file (`AGE-SECRET-KEY-PQ-1…`, as `age-keygen -pq` writes it). It must be
   readable by the user `bin/backup` runs as. A relative path is a usage
   error (exit `2`). A file that can't be read ends the command with
   `identity_file_unreadable`, and one that doesn't hold exactly one such key
   with `identity_file_invalid`; nothing is checked, and the file's content
   is never printed.
2. **Else, in key mode, the node's own key** (`BACKUP_ENCRYPTION_KEY_FILE` or
   `BACKUP_ENCRYPTION_KEY`). `bin/backup` starts a VM of its own
   ([Where each command runs](backup-cli.md#where-each-command-runs)), so the
   variable has to be set in the environment you run it in, as it is for
   the node.
3. **Else none.** A recipient-mode node holds no key: `verify` checks only
   the encrypted files' checksums and sidecar, and `preflight` blocks an
   encrypted component (`encrypted`), its detail naming `--identity-file`
   and the `age -d` command that decrypts each file by hand.

Starting point: the backup's files are in this node's `BACKUP_DIR` (the
dump in `db/`, the media set in `media/`, each beside its `.sha256`), and
you are in the release directory.

1. **In recipient mode, or with the offline key, put the key in a file**
   that only the user running `bin/backup` can read, as in step 2 of
   [Restoring an encrypted backup](#restoring-an-encrypted-backup). Never
   paste the key on the command line. (`bin/backup` won't echo an argument
   that looks like an age secret key in its usage errors, but your shell
   history and the process list still see it.) In key mode, skip this step.
2. **Verify it:**

   ```bash
   bin/backup verify 20261126-031700 --identity-file /root/kiln-backup-key.txt
   ```

   Leave out `--identity-file` in key mode. Each encrypted file gets a
   `decrypt` check: the whole file is decrypted into nothing, which
   authenticates every chunk. A dump that passed is then streamed into
   `pg_restore --list`:

   ```text
     ok      sha256     kiln-db-20261126-031700.dump.age: matches the digest the backup recorded
     ok      sidecar    kiln-db-20261126-031700.sha256: lists the recorded digests
     ok      decrypt    kiln-db-20261126-031700.dump.age: decrypts with the key (3f1c0a9e5b7d2c44): every chunk authenticated
     ok      pg_restore kiln-db-20261126-031700.dump.age: pg_restore --list reads the decrypted dump
   ```

   The id in brackets is the first 16 hex digits of the key's id, as
   **Backups → Settings** shows it. Media parts get the `decrypt` check only.
   With `--json`, each `decrypt` check carries `key_ids`, the full
   `sha256:…` ids the backup recorded for the file. The command exits `0`
   when the backup verified.
3. **Before a restore, run the preflight with the same key:**

   ```bash
   bin/backup preflight 20261126-031700 --identity-file /root/kiln-backup-key.txt
   ```

   Its **Backup** section has a `decrypt` line for each encrypted file
   ("decrypts with the key given: every chunk authenticated"), then the
   dump's listing and migration versions, read from the decrypted stream as
   for a plaintext dump. The rest is as in
   [Check a backup before a restore](backup-cli.md#check-a-backup-before-a-restore).
   Reading the versions from a pipe decrypts most of the dump again, so an
   encrypted dump takes longer to check than a plaintext one.

Nothing decrypted is written to disk: the plaintext exists only in the
command's memory and on its way into `pg_restore`'s standard input, and
`pg_restore` may not write a file. When `verify` decrypts, it gets the
preflight's protections: Erlang's crash file is turned off before the key
is read, and its work runs in a process that logs nothing. `bin/backup`
turns off core files for every `verify` and `preflight`, and refuses to run
when it can't (`core_limit`). `mix kiln.backup.verify` and
`mix kiln.backup.preflight` don't turn off core files.

A key was asked for, so a check that couldn't use it fails: `verify` is not
verified and exits `1`, and the preflight blocks. What each failure means:

| Code | Meaning |
|---|---|
| `wrong_key` | The file isn't encrypted to this key. `verify` names the keys it needs by their short ids (`--json`: `key_ids`); the preflight puts the full ids in the check's `values`. Compare them with **Backups → Settings** or the file's `key_ids` in `manifest.json`. |
| `header_damaged` | The backup recorded this key, but the file's header doesn't open with it. |
| `wrong_key_or_damaged` | The file doesn't open with this key, and the backup recorded no key ids to tell which. |
| `damaged` (`verify`), `encrypted_damaged` (`preflight`) | The header opened, but the content is damaged or cut short. Fetch the file again, or use another copy. |
| `decrypt_changed` (`verify`), `files_changed` (`preflight`) | The dump decrypted in full, then stopped decrypting while `pg_restore` read it: it changed in between. |
| `no_ml_kem` | This node's crypto library has no ML-KEM-768, so nothing was decrypted. Run it where OTP is built against OpenSSL 3.5 or later. |
| `key_unreadable` | Key mode, and the configured key couldn't be read now. Pass `--identity-file`. |

The full list of codes and the JSON fields is in
[An encrypted backup](backup-cli.md#an-encrypted-backup).

### Restoring an encrypted backup

`scripts/restore.sh` restores an encrypted dump or media set as it restores
a plaintext one, given the private key the files were encrypted to: the
offline key you made, or the server's own key in key mode. It runs on the
host, not in the image, so the host needs `age`.

Starting point: the `.age` files and their `.sha256` sidecar are in one
directory on the host that will run `restore.sh` (steps 2 and 4 of the
Restore runbook, below), and you have the key file.

1. **Install `age` 1.3 or later, with `age-keygen`, on that host.** Debian
   13's `age` package is 1.2.1 and Ubuntu 24.04's is older: neither reads
   post-quantum keys. Install an upstream release from
   [github.com/FiloSottile/age/releases](https://github.com/FiloSottile/age/releases)
   (1.4.0 is current), or build it with Go
   (`go install filippo.io/age/cmd/...@latest`). On Linux x86-64:

   ```sh
   curl -fsSLO https://github.com/FiloSottile/age/releases/download/v1.4.0/age-v1.4.0-linux-amd64.tar.gz
   tar -xzf age-v1.4.0-linux-amd64.tar.gz
   sudo install -m 0755 age/age age/age-keygen /usr/local/bin/
   age --version     # v1.4.0
   ```

   `restore.sh` checks it for you before it touches the target: it makes a
   throwaway post-quantum key and decrypts one byte with it, and refuses an
   `age` that can't.
2. **Put the key in a file that only you can read**, for example
   `install -m 0600 /dev/null ~/kiln-restore-key.txt`, then copy the key in
   with an editor or from the file `age-keygen -pq -o` wrote. Its `#`
   comment lines are fine. Never paste a key on a command line: it lands in
   your shell history and in the process list.
3. **Run the restore with `RESTORE_IDENTITY_FILE` set to that file**, and
   the `.age` file as the argument. For the database:

   ```bash
   RESTORE_IDENTITY_FILE=$HOME/kiln-restore-key.txt \
   RESTORE_DATABASE_URL=postgres://…/kiln_prod \
   RESTORE_KEEP_ADMIN=you@example.com \
     ./scripts/restore.sh db kiln-db-<stamp>.dump.age
   ```

   Expect `==> Verifying checksum from kiln-db-<stamp>.sha256` and
   `kiln-db-<stamp>.dump.age: OK`, then
   `==> Decrypting kiln-db-<stamp>.dump.age to check it (key from RESTORE_IDENTITY_FILE)`,
   then the confirmation prompt and the rest of the output step 3 of the
   runbook describes, ending in the same `KILN_RESTORE_ACCESS_STATUS=…`
   line. `drill` takes the key the same way. For media, give any part, as
   for plaintext:

   ```bash
   RESTORE_IDENTITY_FILE=$HOME/kiln-restore-key.txt \
   RESTORE_MEDIA_DIR=/data/kiln/uploads \
     ./scripts/restore.sh media kiln-media-<stamp>.part01.tar.gz.age
   ```

   Expect the checksum lines, one `==> Decrypting … to check it` line per
   part, then `==> [1/N] Extracting …` per part and `done.`
4. **Remove the key file** from the host if it doesn't belong there (the
   offline key, say).

Without `RESTORE_IDENTITY_FILE`, `restore.sh` uses the backup server's own
key when it runs where that is set: `BACKUP_ENCRYPTION_KEY_FILE`, or the
value in `BACKUP_ENCRYPTION_KEY`. `RESTORE_IDENTITY_FILE` wins over both;
with both of those set and no `RESTORE_IDENTITY_FILE`, it refuses. The
output always says which variable the key came from, and never shows the
key.

What it does, in order, for each encrypted file:

1. checks the file against its sidecar, over the encrypted bytes. With no
   sidecar it warns, and `RESTORE_REQUIRE_CHECKSUM=1` refuses, as for a
   plaintext dump; a media set gets the same no-sidecar handling as a
   plaintext one, so a part set without its sidecar also needs
   `RESTORE_ALLOW_PARTS_WITHOUT_CHECKSUM=1`;
2. decrypts it once into nothing. `age` authenticates every chunk and checks
   the end of the file, so a wrong key, a damaged file or one cut short
   stops here, before anything reads its contents. For media, every part is
   checked before any is read;
3. decrypts it again, streaming the bytes into `pg_restore` (the listing
   that checks it is a dump, then the load) or into `tar` (the listing that
   checks for unsafe paths, then the extraction).

No decrypted copy of a dump or archive is written to disk, and the key
reaches `age` only through a pipe, never a command line. Each file is
decrypted several times (three for a dump, four for a media part), so an
encrypted restore takes longer than a plaintext one.

Decrypting proves the file is whole and was encrypted to your key. It does
not prove Kiln wrote it: anyone who has a recipient (the public half of a
key) can make a valid file for it. Fetch backups from storage you trust, as
for plaintext ones.

What can go wrong. Each message ends with "nothing was restored" (`db`,
`drill`) or "nothing was extracted" (`media`) unless the table says
otherwise:

| Message (abridged) | Meaning |
|---|---|
| `<file> is encrypted (age), and no key is set to decrypt it. Set RESTORE_IDENTITY_FILE …` | No key was given. Set `RESTORE_IDENTITY_FILE` (step 3), or decrypt by hand (below). The sidecar, if there was one, was checked first. |
| `RESTORE_IDENTITY_FILE does not name a readable file` (or `BACKUP_ENCRYPTION_KEY_FILE …`) | The path is wrong, or the user running `restore.sh` can't read it. |
| `both BACKUP_ENCRYPTION_KEY and BACKUP_ENCRYPTION_KEY_FILE are set: unset one, or set RESTORE_IDENTITY_FILE` | The server's two key variables are both set in this shell. |
| `age is not installed: decrypting a backup needs age 1.3 or later and age-keygen on PATH` | Install it (step 1). Checked before the target is read. |
| `this age (…) cannot read post-quantum keys: decrypting a backup needs age 1.3 or later` | The `age` first on `PATH` is too old, typically the distribution's package. Install an upstream release (step 1). |
| `could not decrypt <file>: it was encrypted to another key (this one's key id is sha256:…), or its header is damaged (age: no identity matched any of the recipients)` | Most likely the wrong key. The id is the one Kiln records for the key you gave: compare it with the file's `key_ids` in `manifest.json`, or its first 16 hex digits with the short ids **Backups → Settings** shows. |
| `could not decrypt <file>: the key in <variable> could not be read: it must hold an age post-quantum identity (AGE-SECRET-KEY-PQ-1…)` | The key itself is not one age can read: a classic `AGE-SECRET-KEY-1…` key, a public `age1pq1…` recipient, or a key with a typo. Spaces and a Windows line ending around it are ignored, as the app ignores them. The backup file was not looked at. |
| `age stopped part way through decrypting <file> … did the file change since it was checked?` | The file decrypted cleanly when it was checked, then failed during the load: something changed it in between. The restore reports errors and ends the restored database's access as usual; restore again from a copy nothing is writing to. |
| `could not decrypt <file>: the file is damaged or cut short (age: …)` | The file was cut short or changed after it was encrypted. Fetch it again, or use another copy. A sidecar usually catches this first, as a checksum failure. |
| `pg_restore cannot read kiln-db-<stamp>.dump.age — nothing was restored or ended` | It decrypted, but what is inside is not a dump this `pg_restore` can read. |
| `refusing to mix encrypted (.age) and plaintext archives in one set` | A media set holds both. Pass one kind. |
| `decrypting or extracting <part> failed part way — <dir> may hold part of this set` | After every part passed its checks, decrypting or extracting one failed (a full disk, say). `RESTORE_MEDIA_DIR` holds what was extracted so far. Fix the cause and run it again. |

**By hand.** `restore.sh` can still restore a file you decrypted yourself,
for example on a host where you can't install `age` 1.3 next to the
database. Check the encrypted file against its sidecar first, then decrypt
it into another directory and restore the decrypted file:

```sh
cd /var/lib/kiln/backups/db &&
  sha256sum --strict -c kiln-db-20261214-031700.sha256
mkdir -p /restore-work
age -d -i /path/to/backup-key.txt \
  -o /restore-work/kiln-db-20261214-031700.dump \
  /var/lib/kiln/backups/db/kiln-db-20261214-031700.dump.age
scripts/restore.sh db /restore-work/kiln-db-20261214-031700.dump
```

This writes a decrypted copy to disk: keep `/restore-work` on storage you
would trust with the database, and delete it afterwards. `age` checks that
the file decrypts whole. There is no sidecar beside the decrypted copy, so
`restore.sh` warns that it can't check its checksum (and refuses with
`RESTORE_REQUIRE_CHECKSUM=1`). For media, decrypt every part of the set
into the same directory first; a set of parts restored without its sidecar
also needs `RESTORE_ALLOW_PARTS_WITHOUT_CHECKSUM=1`.

### Read and download the log of a backup

Each backup run keeps a log: one line per thing a step recorded, with its
time, level (Info, Warning or Error) and step. History shows a run's outcome
and its error; the **Log** tab shows every line, which is where to look when
a backup failed, retried an upload or skipped a destination's retention
(part of #2230). The reasoning is in
[ADR 0092](decisions/0092-a-backup-runs-log-is-shown-and-downloaded-redacted-refused-while-the-console-shares-an-origin-without-an-audit-event.md).

Starting point: you are a platform admin, and `KILN_CONSOLE_HOST` is set or
there is only one organization (see "Refused while the console shares an
origin" below).

1. Open **Backups** (`/editor/backups`) and scroll to **History**. Each row
   has **View log**.
2. Click **View log** on the backup you want. The **Log** tab opens
   (`/editor/backups/log?run=<run id>`) with that backup chosen in the
   **Backup** picker. Opening the tab itself, from the tab bar, shows the
   backup that is running now (the one holding the backup lock), else the
   newest.
3. Read the summary card: the stamp, the status, the trigger, the
   **Database** and **Media** badges, **Started** and **Finished** (UTC), and
   the run's error when it has one. Below it, one row per log line, oldest
   first.
4. To see only what went wrong, click **Warnings and errors** or **Errors**
   (each shows its count); **All** goes back. The level is kept in the URL
   (`&level=warn`, `&level=error`), so a link to it opens the same view.
5. To look at another backup, choose it in **Backup**. The picker lists the
   newest 25 as "2026-11-07 03:17 UTC · Scheduled · Succeeded", plus the one
   shown when it is older.
6. To keep a copy, click **Download log**. The browser saves
   `kiln-backup-log-<stamp>.txt`, every level, whatever level the page
   shows.

What you see on the tab:

- **A dropped-lines marker.** A log keeps at most 200 lines: the first 50,
  the last 149, and one marker between them. The marker says how many, as
  "37 lines were dropped to keep the log small", and is shown at every
  level, so a filtered view never hides that lines are missing. The
  download keeps the stored line, with the same count: `WARN  truncated 37
  log entries were dropped to bound the log`. The count is every line the
  backup's log has lost, including lines dropped before a resumed or
  re-sent backup added more.
- **Lines arrive at step boundaries.** A step writes the run when it
  finishes, so a long media archive or upload adds its lines in one go at
  the end, not as it works. While the backup runs the page says "Live: new
  lines appear as each step finishes." and reads it again every 3 seconds,
  and about half a second after each step's write on a node clustered with
  the one that ran it ([Follow a running backup](#follow-a-running-backup)).
  It stops by itself when the run finishes, and after an hour it stops and
  says "This page stopped checking for new lines. Reload it to follow the
  backup again." The backup's next step starts it again on a clustered node.
- **A long log** has **Jump to latest** above it (more than 10 lines). The
  newest line is at the bottom, and the page does not scroll on its own.
- **Cron's backups** carry only what the importer recorded: a line saying
  the run was found in the backup directory, and one more if it was left
  half-written. The card says "A backup made by scripts/backup.sh. Its full
  output is in the host's cron log."
- **No backups yet** when History is empty, and "This backup recorded no log
  lines." for a run with none.

**Redacted twice.** Every line was redacted when it was stored
([Secrets in history](#secrets-in-history)). It is redacted again each time
it is shown or downloaded, with what this server knows now: the password in
`DATABASE_URL`, the values of `PGPASSWORD`, `RCLONE_CONFIG_PASS`,
`AWS_SECRET_ACCESS_KEY` and `AWS_SESSION_TOKEN` when they are set (each at
least six characters), and the patterns (URL userinfo, `key=value`
credentials, rclone connection strings). A secret
set or rotated after the line was written, or a pattern a later release
adds, so applies to old lines too. A destination's credentials are removed
by those patterns, not by value, and a password `DATABASE_URL` no longer
carries isn't known at all. The trigger and the step names go through the
same redaction. Control characters (escape sequences in rclone or pg_dump
output above all), C1 controls and bidirectional overrides are shown as
`�` (U+FFFD), on the page and in the file, so the download is safe to `cat`
in a terminal.

**The download.** `GET /editor/backups/runs/<run id>/log.txt`, a
`text/plain` attachment that is never cached. A few `#` lines describe the
run, then a blank line, then one line per entry, `<time> <LEVEL> <step>
<message>`, with a message's further lines indented by two spaces:

```text
# Kiln backup log
# Backup: 20261107-031700 (schedule, failed)
# Started: 2026-11-07T03:17:00Z
# Finished: 2026-11-07T03:24:41Z
# Components: db, media
# Origin: app
# Error: off-site copy failed

2026-11-07T03:17:00Z INFO  start Backup started (schedule)
2026-11-07T03:18:12Z INFO  dump Database dump verified (48213520 bytes)
2026-11-07T03:24:40Z ERROR offsite Copy of kiln-db-20261107-031700.dump to NAS failed: exit 1
  Failed to copy: dial tcp 10.0.0.5:22: i/o timeout
```

A running backup's log downloads as far as it has been written. Downloads
share the `:export` budget with backup file downloads and the content-list
and security-log exports: 10 a minute per account, counted on each server.
A download is not written to the instance security log; each one is logged
by the server at info, as `backup log download user_id=… run_id=… stamp=…
entries=…`.

**Refused while the console shares an origin.** A log names destinations,
hosts, paths and timings across every organization's backups. With
`KILN_CONSOLE_HOST` unset and more than one organization, or while a server
can't tell how many organizations there are, the tab shows no backup at
all, only "Backup logs are hidden: the console shares its address with your
organizations' sites (KILN_CONSOLE_HOST is unset and there is more than one
organization), so a site's injected code could read them. Set
KILN_CONSOLE_HOST to see them here.", and the download is refused. It asks
again each time the page changes and at every re-read, so a second
organization created while the tab is open hides the log at the next one.
**View log** stays on History and leads to that note. History itself is not
hidden by this.

#### What the log download answers

A refusal is a short plain-text page that ends `error: <code>` (the `429` is
the usual rate-limit page instead). The checks run in the order of the
table, and only a download of a backup that is found counts against the
limit: a `403` or a `404` spends nothing, so a mistyped or stale link
doesn't use up your downloads. A `403` answers the same whether the id is
a backup's or not.

| Status | `error` | Meaning |
|---|---|---|
| `403` | `admin_required` | You are not a platform admin now, or not signed in. |
| `403` | `console_shares_origin` | Backup logs are off (above). The page says "Backup logs are off while the console shares its address with your organizations' sites. Set KILN_CONSOLE_HOST to read them." |
| `403` | `cross_site_request` | The browser said the request came from another site, or as an image, script or frame rather than a page or a same-origin `fetch` (`Sec-Fetch-Site` other than `same-origin` or `none`, or `Sec-Fetch-Dest` other than `document` or `empty`). Download it from the **Log** tab. A request without those headers, from `curl` or an older browser, is let through. |
| `404` | `not_found` | The id isn't a run's, or isn't a UUID: "That backup isn't in the history." |
| `429` | | Over 10 downloads and exports a minute. Wait for `retry-after`. |
| `200` | | The log. |

On the tab itself, a `?run=` that isn't a backup's shows the same "That
backup isn't in the history." as a flash and opens the default backup. If a
3-second read fails, the page keeps what it read last, stops following, and
says "Couldn't read this backup's log again. The page shows what it read
last."

### Reports and alerts (#2229)

When a backup ends, Kiln tells the platform admins: an email, and for a
backup that went wrong, a notice in the bell. Before v1.14.0 a failed
backup was silent unless someone opened the Backups page. This covers in-app
backups and cron's: a cron backup is reported once History imports it
(see "Cron's backups appear in History" above). The
reasoning is in
[ADR 0094](decisions/0094-a-backup-report-is-enqueued-in-the-runs-terminal-write.md).
A schedule can also ping an outside check after each backup it takes
([Ping an outside check after each scheduled backup](#ping-an-outside-check-after-each-scheduled-backup)),
and the alarm names a destination no backup has reached in time
([Check that each destination is still reached](#check-that-each-destination-is-still-reached)).

Only platform admins are told, because a backup covers every site. Site
admins, editors and viewers get nothing, whatever their settings say.

#### What each outcome sends

| Outcome | Bell notice (every platform admin) | Email under **Failures only** (the default) | **Every run** | **Off** |
|---|---|---|---|---|
| Failed, or written here but no off-site destination reached | "A backup failed" | Yes | Yes | No |
| Succeeded, but reached only some off-site destinations | "A backup reached only some destinations" | Yes | Yes | No |
| Succeeded | None | No | Yes | No |
| Skipped (this server couldn't take it) | None | No | Yes | No |
| Canceled | None | No | Yes | No |

The email setting mutes the email only. Every platform admin gets the bell
notice of a failed or partly off-site backup, whatever they chose.

#### Choose which backups you are emailed about

Starting point: you are signed in as a platform admin. Nobody else sees
this setting.

1. Open **Your settings** (`/editor/settings`) and go to **Email
   notifications**. Under **Backup emails** there are three choices:
   - **Failures only**: "Failed backups, and backups that reached only some
     off-site destinations". The default.
   - **Every run**: "A report after every backup, whatever its outcome".
   - **Off**: "No backup emails".
2. Pick one.
3. Click **Save preferences**. The page says "Notification preferences
   saved."

The choice is yours alone. A platform admin can change another account's
other notification preferences, but not this one: a failure alert that
someone else can turn off is one an intruder would turn off first. The
change is refused with "can only be changed by the account holder".

A report that is already queued checks the setting again when it is sent,
so choosing **Off** stops one still waiting to go out. The exception is a
recovery report of a failure you were emailed about (see "When a failed
backup recovers" below), which is still sent.

#### What the email says

The email is in English, goes to the address on your account through the
instance's mail relay (never a site's own relay), and is sent only while
you are still a platform admin and your address is not on the instance
suppression list. A failure report looks like this:

```text
Subject: Backup failed on Example Site: Every day at 03:17 (UTC)

The backup 20261127-031700 failed.

For: Every day at 03:17 (UTC)
Started: 2026-11-27 03:17:00 UTC
Finished: 2026-11-27 03:17:42 UTC
Took: 42 s
Components: db

Errors:
- pg_dump exited 1: connection to server failed

Open the backup: https://console.example.com/editor/backups?run=<run id>
Read its log: https://console.example.com/editor/backups/log?run=<run id>

You get this because you are a platform administrator and your backup emails are set to failures only. You can change that under Your settings, Email notifications. Failed backups always appear in your notifications.
```

The subject starts with what happened: "Backup failed", "Backup partly
off-site", "Backup report: succeeded", "Backup skipped", "Backup canceled",
"Backup recovered" or "Backup finished after all". After the site name comes
what the backup was for: its schedules, or its trigger (`manual`, `cron`,
or an operator's `BACKUP_TRIGGER`) when it had none. The body adds the size
of each component, whether every file verified, one line per destination
with how many files it took, and up to five lines of the run's error and
five of its log's errors ("More lines are in the log." when there were
more).

Every piece of text taken from the run has its credentials redacted again
and its control characters replaced, as the **Log** tab does
([Read and download the log of a backup](#read-and-download-the-log-of-a-backup)).
An error line may still name a path or a host. The email never includes a
destination's key (an rclone remote's name), file paths, checksums, or
anyone's name or address.

#### The bell notice

A failed or partly off-site backup puts a notice in the bell of every
platform admin: "A backup failed" or "A backup reached only some
destinations", with the site name and a line such as
"20261127-031700 (Every day at 03:17 (UTC)) pg_dump exited 1: connection to
server failed". Selecting it opens **Backups**.

- **One notice, not one per run.** While your notice is unread, a newer
  failure replaces its line, so the notice always says the latest one.
- **Opening Backups marks it read.** The next failure after that is a new
  notice.
- **In another site's console**, the bell and the inbox show only the count,
  "1 unread platform alert", with "Open them in the default site's console",
  as for the platform security alerts
  ([Security alerts](security-alerts.md)). The notices live in the default
  site.

The **Overview** page's red backup strip already shows a failed backup and
a partly off-site one
([Check the last backup of each component](#check-the-last-backup-of-each-component)).
The bell reaches you without opening it.

#### When a failed backup recovers

A failed in-app backup that you resume and that then succeeds is reported
as recovered: "Backup recovered", "The backup 20261127-031700, which failed
earlier, was resumed and has now succeeded." It goes to everyone who was
emailed the failure and hasn't switched to **Off** since, and to everyone
set to **Every run**. When it reached only some destinations, it goes to
**Failures only** admins as well, and the sentence adds "though not every
off-site destination was reached". Each admin's unread "A backup failed"
notice about that backup is marked read. A notice that has since been
replaced by another backup's failure stays unread: that one hasn't
recovered.

A cron backup that History first recorded as Interrupted and that turned
out to have finished
([If the run finished after all](#if-the-run-finished-after-all)) is
reported the same way, with "Backup finished after all" and "The cron backup
20261127-031700, which was recorded as interrupted, finished after all."

Who was emailed the failure is read from the finished mail jobs, which are
pruned after 7 days. A recovery later than that is emailed by setting only.

#### Cron backups and the flood guard

A cron backup is reported when History imports it, which is when a
platform admin opens the Backups page, after every in-app backup, and on
each run of the last-good marker sync (every 15 minutes by default). So its
report can arrive up to one of those intervals after cron finished.

Two rules stop an import from mailing a report per backup ever taken:

- **A backup that finished more than 48 hours ago is imported without a
  report.** Pointing a fresh install at a directory of old backups, or
  restoring the database, sends nothing about them.
- **Of several new successes, only the newest is reported.** When an
  imported backup that succeeded or was skipped is reported, and a newer
  imported backup already has an outcome, it sends nothing. Ten cron
  successes imported at once send one **Every run** report. A failed or
  partly off-site cron backup is always reported, and so is a recovered one.

#### What is not reported

- **A re-send.** [Re-send a partly off-site backup](#re-send-a-partly-off-site-backup)
  sends no report, even when it reaches every destination, and leaves the
  "A backup reached only some destinations" notice as it is. Open Backups to
  read it.
- **A backup that never starts.** No run, no report. Keep `BACKUP_PING_URL`
  set for cron (see "Silence must be an alarm" at the top of this guide), and
  give each in-app schedule a
  [ping URL](#ping-an-outside-check-after-each-scheduled-backup).
- **A backup an older node finishes during a rolling deploy.** See
  [Rolling back past backup reports](releasing.md#rolling-back-past-backup-reports).

#### What can go wrong

| What you see | What it means |
|---|---|
| No **Backup emails** under Email notifications | You are not a platform admin. Only platform admins are sent backup reports. |
| "can only be changed by the account holder" | Someone other than the account holder tried to change its backup emails. Ask them to change it themselves. |
| A failure in the bell, but no email | Your backup emails are **Off**, your address is on the instance suppression list, or the instance relay is failing (the job retries on the mail backoff for about five days). |
| A failure report arrives about a minute after the backup ended | By design: a failed backup's report waits a minute, so the log and destinations that are recorded just after an interrupted backup fails are in it. |
| A failure report says "It has been resumed since; a later report says how that ended." | The backup was resumed before its failure report went out. The resume's own outcome is reported separately. |
| The server log says `Backup report of <stamp> not enqueued: …` | The report job could not be queued, so the write that would have recorded the backup's outcome failed with it: a report and its outcome commit together or not at all. The same failure emits the `[:kiln_cms, :backups, :report, :not_enqueued]` telemetry event, with the run's `status` in its metadata. |

### Ping an outside check after each scheduled backup

A schedule can have a **ping URL**: a check at a dead-man's-switch service
such as [healthchecks.io](https://healthchecks.io), which alerts you when
the pings stop (#2229). The reports above come from inside Kiln, so they say
nothing when the whole server, its database or its job queue is down. A check
outside does: when a scheduled backup doesn't ping on time, the service
alerts you, whatever stopped it.

Each schedule has its own URL, because a check expects pings at its own
period, and the schedule's interval is that period. `BACKUP_PING_URL` stays
cron's: `scripts/backup.sh` requests it after its own successful run, and
the app never requests it. If the app pinged it too, a cron job that had
stopped running would still look alive.

**Before you start:** a platform admin account, an in-app schedule (or the
**Add a schedule** form open), and a check created at the service, with its
period set to the schedule's interval and a grace period at least as long
as a backup takes. In production the URL must be `https://`, and its host
must resolve to public addresses only.

1. Open **Backups** (`/editor/backups`) and click the **Schedule** tab.
2. Click **Edit** on the schedule's card (or **Add a schedule**). Under
   **Dead-man's switch ping URL**, the form explains what is pinged, and
   says "If cron has BACKUP_PING_URL set, cron pings it after its own
   backups; the app never does."
3. Paste the check's URL into **Ping URL**, for example
   `https://hc-ping.com/1f9e0c2a-6b7d-4e1c-9a55-3c2d8e4f7b10`.
4. Click **Save schedule**. The page flashes "Schedule saved." The card now
   reads "Ping URL: https://hc-ping.com/…/7b10" and "No ping sent yet".
5. After the schedule's next backup, the card reads "Last ping: success at
   2026-11-28 03:05 UTC", or "Last ping: fail at …" when that backup failed.
   The check at the service shows the ping too.

From a release console, the same change is one call, with `admin` and `s`
as in
[Manage schedules from a release console](#manage-schedules-from-a-release-console):

```elixir
{:ok, s} =
  KilnCMS.Backups.update_backup_schedule(
    s,
    %{ping_url: "https://hc-ping.com/1f9e0c2a-6b7d-4e1c-9a55-3c2d8e4f7b10"},
    actor: admin
  )
```

`%{ping_url: nil}` removes it.

#### Which backups ping

| The backup | What it requests |
|---|---|
| A scheduled backup that succeeded, reaching every off-site destination or with none configured | The URL |
| A scheduled backup that failed, including one failed by the stale-run sweep, or by a refused or canceled resume of a run that had stopped | The URL with `/fail` added to its path |
| A scheduled backup that succeeded but is **Partly off-site**, or was not copied off-site at all | The URL with `/fail` added |
| A failed scheduled backup that you resumed and that then succeeded | Nothing |
| A scheduled backup narrowed to fewer components than the schedule backs up (a database and media schedule run on a node with no media directory) | Nothing |
| **Back up now**, a console backup, cron's backups, a skipped or canceled backup, a re-send | Nothing |

- **The `/fail` URL** is the URL with `/fail` appended to its path, any
  trailing `/` dropped first and the query kept: `https://hc-ping.com/<uuid>`
  becomes `https://hc-ping.com/<uuid>/fail`. That is healthchecks.io's
  convention. Only a service that supports it alerts at once on a failure.
  Another service gets a request for a path it doesn't know, which it may
  answer with an error (the card then shows it), and alerts when the next
  success ping is late.
- **A resumed failure doesn't ping success.** Its failure already pinged
  `/fail`, so the check stays down until the schedule's next backup
  succeeds. The "Backup recovered" email still says it recovered.
- **A narrowed backup pings neither way.** It didn't back up everything the
  schedule covers, so a success would be untrue, and nothing failed. The
  check alerts when the next ping is late. What counts is the schedule's
  components when the ping is sent.
- **One backup for several schedules** (windows that fell together) pings
  each schedule's own URL.
- **A late ping never overrides a newer one.** Just before each request,
  the ping claims the check for its backup, which works only if no ping of
  a later-finishing backup has claimed it. A `/fail` still retrying when
  the next backup has succeeded and pinged is dropped, unsent, so the check
  isn't marked down after it came back up. Two requests can still overlap
  when the newer ping claims while the older one's request is in flight;
  the older one's outcome is then not recorded on the card.

The ping is queued in the same transaction that records the backup's
outcome, as the report is
([ADR 0094](decisions/0094-a-backup-report-is-enqueued-in-the-runs-terminal-write.md)),
so an outcome that commits always has its ping, and one that rolls back has
none. A ping that fails never changes the backup.

#### Change or remove the URL

The URL is a credential: whoever has it can ping the check. It is handled
as a webhook URL is
([ADR 0028](decisions/0028-webhook-urls-are-credentials-masked-wherever-they-are-shown-exported-or-logged.md)):

- **The form never holds it.** On **Edit**, **Ping URL** is empty, with
  "Leave blank to keep the current URL." under it and "Current URL:" with
  the URL masked beside it. Leave it blank to keep the URL, type a new one
  to replace it, or tick **Remove the ping URL** and save to clear it,
  whatever the box holds.
- **It is masked everywhere it shows**: the scheme and host, then `/…/` and
  the last four characters of the rest, on the card and in the form. The
  job that sends a ping carries the schedule's id, never the URL; the log
  and telemetry carry the masked URL or none.
- **The security log names it, never its value.** A change records
  **Backup schedule changed** with `ping_url` among the changed fields. A
  URL set when the schedule is created is not in **Backup schedule
  created**; its next change is.
- **Changing or removing it clears the last ping**, so the card's last-ping
  line is always about the URL it shows.
- **Two admins editing it at once: the last save wins.** Unlike the
  schedule's other values, a change to the ping URL alone doesn't make an
  open form's save refused, and the refused-save table never shows it.

#### When a ping doesn't get through

The card keeps the last ping that got through, "Last ping: success at …"
(or "No ping has got through yet"), and adds "Last ping didn't get through:"
with what went wrong. The next ping that gets a `2xx` clears it. The server
log has a warning, `Backup ping (fail) of schedule <id> to <masked URL>
failed (attempt 2): answered HTTP 503`. The answer's body is never read,
stored or logged: the status alone decides.

A timeout, a connection failure, a name that didn't resolve and a `5xx` are
retried, up to five attempts in all. A redirect, any other status and a
refused address are recorded once and not retried.

| The card says | What it means |
|---|---|
| "answered HTTP 404" (or another `4xx`) | The service doesn't know that URL: the check was deleted, the URL was mistyped, or, after a failure, the service doesn't support the `/fail` path. |
| "answered HTTP 503" (or another `5xx`) | The service had a problem. Retried. |
| "answered with a redirect (HTTP 301), which isn't followed" | The URL has moved, often from `http://` to `https://` or to another host. Save the URL it redirects to. |
| "refused: the URL must not resolve to a private or link-local address" | The host resolved to a private address when the ping was sent, although it didn't when the URL was saved. Every ping checks the address again and connects only to the one it checked. |
| "timed out", "timed out resolving the host name", "the host name could not be resolved", "couldn't connect" | The service, or DNS, couldn't be reached within 5 seconds to connect and 5 to answer. Retried. |

Saving a URL can be refused under the field:

| Message | Meaning |
|---|---|
| "must use HTTPS" | Production accepts only `https://` URLs. |
| "must not target private or link-local addresses", "must not resolve to a private or link-local address", "must not target loopback or internal hostnames", "must not target .local hostnames", "must not target .internal hostnames" | The check is on your own network, which a ping URL may not reach. There is no list of private hosts to open, as `BACKUP_S3_PRIVATE_HOSTS` does for S3: keep an internal check on cron's `BACKUP_PING_URL`. |
| "must not include a user name or password" | The URL has `user:password@` before the host. The mask would drop it without saying so; use a check URL that carries its token in the path. |
| "hostname could not be resolved", "hostname resolution timed out" | The host didn't resolve when you saved. Check the spelling. |
| "must be a valid URL with a host" | It isn't a URL. |
| "Only a platform admin can change backup schedules." | Only platform admins set a ping URL. |

#### What it does on the network

Each ping is a `GET` from a `KilnCMS.Backups.PingWorker` job on the
`webhooks` queue, the queue of the other outbound requests to hosts an admin
chose. It goes through `KilnCMS.SafeFetch`: the address is checked again
and pinned, no redirect is followed, and the answer is cut off at 1 KiB.
The job has five attempts, so during a rolling deploy a node of the
previous release, which has no such worker, fails it and a newer node runs
it. Rolling back is in
[Rolling back past backup schedule pings](releasing.md#rolling-back-past-backup-schedule-pings).
The events are `[:kiln_cms, :backups, :ping, :sent]` and
`[:kiln_cms, :backups, :ping, :failed]`
([How an in-app backup runs](#how-an-in-app-backup-runs-2218)). The threat
model's entry is
[Backup ping URL](threat-model.md#backup-ping-url-part-of-2229).

### It needs the client tools in the image

An in-app backup calls `pg_dump`/`pg_restore`, so the runtime image installs
`postgresql-client-18` (#3529). **Its major version must be at least the
server's** — `pg_dump` refuses to run against a newer server but dumps any
older one — so it covers Postgres 18 (Railway's pgvector template) and every
older server. When a deployment moves to a Postgres newer than 18, bump the pin
in the `Dockerfile` first: since #2228 a failed dump stops the boot before
migrations.

Where they are absent, the page says so and the button is disabled rather than
failing at the point of use. Cron backups on the host are unaffected either
way.

**The official image ships `rclone`** (since #2482), a pinned release whose
SHA-256 the `Dockerfile` checks at build time; `rclone version` in the
container names it. The app runs as `nobody`, whose home directory does
not exist, so give it the remote's configuration explicitly: either
`RCLONE_CONFIG_<NAME>_*` variables in the app's environment (for
`BACKUP_RCLONE_REMOTE=r2:kiln-backups`: `RCLONE_CONFIG_R2_TYPE=s3`,
`RCLONE_CONFIG_R2_PROVIDER=Cloudflare`, `RCLONE_CONFIG_R2_ACCESS_KEY_ID`,
`RCLONE_CONFIG_R2_SECRET_ACCESS_KEY`, `RCLONE_CONFIG_R2_ENDPOINT`), or an
`rclone.conf` mounted read-only with `RCLONE_CONFIG` pointing at it. A
connection-string remote (`:s3,secret_access_key=…:bucket`) works too: its
parameters reach `rclone` as environment variables, not as a command-line
argument ([Off-site credentials stay out of the rclone command
line](#off-site-credentials-stay-out-of-the-rclone-command-line-2690)), but a
named remote keeps the credentials in separate secrets.
Bumping the pin is a `Dockerfile` change: the comment above the `rclone`
stage says how to take the new version's digest and check its signature.

**A remote with no `rclone` fails the run.** On a custom image that leaves
`rclone` out, with `BACKUP_RCLONE_REMOTE` set in the app's environment, an
in-app backup takes and verifies its local files, then fails at the
off-site step, like any other failed copy. Nothing is tried again within
the run, since no retry installs a binary. With other
[destinations](#send-backups-to-several-destinations) configured, only
`BACKUP_RCLONE_REMOTE` (and any Rclone remote destination) fails, and the
backup succeeds **Partly off-site** if another destination took it. It is
visible ahead of time and afterward:

- **Where backups go** on `/editor/backups` shows an **Off-site** line with
  the remote (credentials masked) and "rclone is not installed in this
  image, so backups taken from this page fail at the off-site copy. Install
  rclone in the image or unset BACKUP_RCLONE_REMOTE."
- With `BACKUP_RCLONE_REMOTE` as the only destination, the run fails with:

  ```text
  Off-site copy FAILED: BACKUP_RCLONE_REMOTE is set but rclone is not
  installed in this image, so no file was copied. The local files are kept.
  Install rclone in the image (the official image ships it) or unset
  BACKUP_RCLONE_REMOTE, then Resume this backup.
  ```

  Its Run log has the error line "BACKUP_RCLONE_REMOTE is set but rclone is
  not installed in this image; nothing was copied off-site", and the server
  log has the same line with the remote, redacted.
- The failure manifest's `offsite` is `null`, and its files stay verified.

Fix it either way: install `rclone` in your image, or, when the host copies
`BACKUP_DIR` off-site by other means (`rclone sync` of `BACKUP_DIR`,
excluding `.work/**`, or a volume snapshot), unset `BACKUP_RCLONE_REMOTE` in
the app's environment. `backup.sh` copies only the files its own run wrote,
so a cron entry alone does not carry the app's backups off-site. A run that
failed this way can be resumed once the image has `rclone`.

### What it deliberately does not do

**Restore.** That is the runbook below, and it stays a documented operations
procedure: an in-app restore means taking the application down and replacing
the database underneath a running BEAM, with a credible answer for a failure
halfway. Akeeba-class complexity, and Akeeba-class risk. The Backups page
says so, and names the two commands to run on the server:
`bin/backup preflight`, which checks a backup first and is designed not to
change anything
([Check a backup before a restore](backup-cli.md#check-a-backup-before-a-restore)),
and `scripts/restore.sh`, which restores it. Neither can be started from the
page.

**Secrets.** `SECRET_KEY_BASE`, the backup encryption key and friends are not in these files and never
will be — see the table above. Rotating them is
[`secrets-rotation.md`](secrets-rotation.md), which is the companion to this
document: this one keeps the data, that one keeps the keys that make some of
the data readable.

## Backups before risky operations (#2228)

A release's migrations change the production database, and the only way back
from one that goes wrong is a backup taken just before it. The schedule's
newest backup can be a day old, and everything written since would be lost on
a restore. So `bin/migrate`, which every boot runs before `bin/server`
([deploy.md](deploy.md#what-happens-at-boot)), takes a database backup first
whenever a migration is pending, and **a backup that fails stops the boot
before any migration runs**.

It is on by default and needs no setting. It does need two things from the
deployment:

- **A `BACKUP_DIR` that survives a restart.** The backup is written there and
  nowhere else (no off-site copy at boot). On a container's own file system it
  is lost at the next restart or deploy
  ([below](#when-backup_dir-does-not-survive-a-restart)).
- **A `pg_dump` that can dump the server**: at least the server's major
  version. The image's `postgresql-client-18` (#3530) dumps every server up to
  Postgres 18, Railway's included; a newer server needs a newer client
  ([client tools](#it-needs-the-client-tools-in-the-image)), and without one
  the boot stops.

The editor's **Empty trash** and **deleting a form that has submissions**
take a backup first too, and hold it until they succeed
([Backups before an editor operation](#backups-before-an-editor-operation)).
The design of the pre-migrate backup is in
[ADR 0098](decisions/0098-a-pre-migrate-backup-runs-beside-the-node-from-disk-only-and-is-pinned-by-keep.md).

### What a boot does before it migrates

`bin/migrate` runs `KilnCMS.Release.migrate/0` under `bin/kiln_cms eval`,
where only the Repo is started: no job queue, no backup heartbeat, and the new
release's code against the old schema. So the backup is written from disk the
way `scripts/backup.sh db` writes one, and touches no backup table. For the
application's own database, in order:

1. **Not configured: skip.** With `BACKUP_ENABLED=false` or
   `BACKUP_BEFORE_MIGRATE=false` it prints one line and migrates:

   ```text
   Pre-migrate backup: skipped. BACKUP_BEFORE_MIGRATE=false, so no backup was taken before the migrations.
   ```

2. **Take the lock.** A Postgres advisory lock (key `7739836656150734706`) on
   a connection of its own, so servers that boot together take one backup. A
   server that finds it taken prints "Pre-migrate backup: waiting for another
   server's to finish." and tries again every second, for at most
   `BACKUP_BEFORE_MIGRATE_TIMEOUT_MINUTES`. The lock is held only while the
   backup is taken and pinned, and released before the migrations run (Ecto's
   own migration lock serializes those), so a waiting server never waits out
   a long migration.
3. **Nothing to back up: skip.** With no pending migration it prints
   "Pre-migrate backup: no pending migrations, none taken." A database with
   no migration applied yet (a fresh install) prints "Pre-migrate backup: a
   new database (no migration applied yet), none taken." Both migrate. The
   first boot of a new installation is never blocked.
4. **Check `BACKUP_DATABASE_URL`**, when it is set
   ([below](#which-database-the-pre-migrate-backup-dumps)).
5. **Reuse a backup that fits**, from a restart of this deploy or one you took
   just before it ([below](#reuse-instead-of-a-second-dump)).
6. **Otherwise dump.** After the [free-space check](#media-backups-in-parts-2218),
   `pg_dump --format=custom --no-owner --no-privileges` writes
   `db/kiln-db-<stamp>.dump`, `pg_restore --list` checks it, and a
   `db/kiln-db-<stamp>.sha256` sidecar and `manifest.json` (trigger
   `pre-migrate`) are written beside it. The dump is `0600`, and a directory
   this step creates is `0700`. With [backup encryption](#encrypting-backups)
   on, the checked dump is then encrypted, and only
   `db/kiln-db-<stamp>.dump.age` is kept.
7. **Pin it** with `db/kiln-<stamp>.keep`, so no prune deletes it while the
   migrations run
   ([whose marker it is](#the-recovery-point-marker-and-the-status-file)),
   and record the outcome `running` in the status file:

   ```text
   Pre-migrate backup: took 20261128-091500 in BACKUP_DIR, pinned by db/kiln-20261128-091500.keep.
   ```

8. **Release the lock and migrate.** On success the marker is removed:

   ```text
   Pre-migrate backup 20261128-091500: migrations applied; its .keep is released.
   ```

   If a migration raises, the marker stays, the status file records `failed`,
   the line below names the backup, and the boot fails as it always has:

   ```text
   Migrations FAILED. The database as it was before them is backup 20261128-091500: BACKUP_DIR/db/kiln-db-20261128-091500.dump, kept by BACKUP_DIR/db/kiln-20261128-091500.keep. Restore it with RESTORE_KEEP_ADMIN=<an admin's email> scripts/restore.sh db, or RESTORE_KEEP_ACCOUNTS=1 for a routine rollback (docs/backups.md, "Restore runbook"); delete the .keep to release it once neither a restore nor a backup hold needs it (the Backups page shows the holds).
   ```

The lines go to the deploy log (standard output). The backup reaches
**History** on the Backups page the next time the app imports from
`BACKUP_DIR`, like a cron backup (see "Cron's backups appear in History"
above), with the trigger `pre-migrate`. Once
its marker is gone it ages like any other dump.

**Boot takes longer**, by as long as the dump takes, which grows with the
database. The image's healthcheck start period and Fly's grace period are
unchanged, so a large database needs one of the ways in
[deploy.md](deploy.md#what-happens-at-boot).

### The settings

Environment only, read by `bin/migrate` at each boot from
`config/runtime/prod/backups.exs` (so set them where the boot command runs,
not on a console):

| Variable | Default | What it does |
|---|---|---|
| `BACKUP_BEFORE_MIGRATE` | `true` | `false` (also `0`, `no`, `off`) takes no backup before the migrations. An unrecognized value keeps it on and warns. |
| `BACKUP_BEFORE_MIGRATE_REUSE_MINUTES` | `10` | A verified dump that finished at most this many minutes ago is used instead of a new one. `0` to `1440`; `0` always takes a new one. |
| `BACKUP_BEFORE_MIGRATE_TIMEOUT_MINUTES` | `60` | How long the dump, its `pg_restore --list` check and, with [backup encryption](#encrypting-backups) on, its encryption may take together, and, separately, how long a boot waits for another server's backup. `1` to `1440`. A dump still running at the limit is stopped, and that is a failure. |
| `BACKUP_BEFORE_ALLOW_FAILURE` | unset | Comma-separated operations whose failed backup does not stop them: `migrate`, `empty_trash`, `delete_form`, or `all`. |
| `BACKUP_BEFORE_EMPTY_TRASH` | `true` | `false` empties the trash at once, with no backup ([below](#backups-before-an-editor-operation)). |
| `BACKUP_BEFORE_EMPTY_TRASH_REUSE_MINUTES` | `10` | A verified in-app backup this recent is held instead of a new one. `0` to `1440`. |
| `BACKUP_BEFORE_DELETE_FORM` | `true` | `false` deletes a form that has submissions at once, with no backup. |
| `BACKUP_BEFORE_DELETE_FORM_REUSE_MINUTES` | `10` | As for Empty trash. |

A count outside its range, or not a whole number, keeps the default and
warns at boot; it is never clamped. `BACKUP_BEFORE_ALLOW_FAILURE` is read the
same strict way: one name it doesn't know (`migrat`, `migrations`) refuses the
whole value, with a boot warning that begins
`BACKUP_BEFORE_ALLOW_FAILURE is set to an unrecognized value`, so nothing is
overridden. A typo never reads as `all`. Names are case-insensitive.

`BACKUP_ENABLED=false` turns this backup off too, along with the rest of the
in-app path. `BACKUP_FREE_SPACE_CHECK` and `BACKUP_LOCK_WAIT_SECONDS` apply
to its dump as to any other.

### Skipped, failed, or let through

**Only two settings skip it**: `BACKUP_ENABLED=false` and
`BACKUP_BEFORE_MIGRATE=false`. Every other reason there is no backup is a
**failure**: no `pg_dump`, `pg_restore` or (with `BACKUP_DATABASE_URL`)
`psql` in the image, no database URL to dump, a `BACKUP_DIR` it can't write,
too little free space, `pg_dump` or `pg_restore --list` failing, the time
limit or the lock wait passed, a `.keep` that can't be made or read back,
a dump that [backup encryption](#when-encryption-stops-a-backup) is on for
and that can't be encrypted, or `BACKUP_DATABASE_URL` reaching another
database. A failure prints one line naming the cause, and the tool's own
output on the next line when there is any, then exits with status 1:

```text
Pre-migrate backup FAILED: pg_dump failed (exit status 1). No migration has run. Fix the cause and deploy again; to migrate without a backup, set BACKUP_BEFORE_ALLOW_FAILURE=migrate (or BACKUP_BEFORE_MIGRATE=false).
  pg_dump said: pg_dump: error: aborting because of server version mismatch …
```

No migration has run, and because the image runs
`bin/migrate && bin/server`, the server does not start. The messages name
variables, never their values: no URL or password is printed.

**`BACKUP_BEFORE_ALLOW_FAILURE=migrate`** (or `all`) lets the migrations run
after a failed backup. The backup is still tried first; only its failure is
let through. While the variable names any operation, every boot says so, and
the [security posture check](security-posture.md#pre-operation-backups)
`core.pre_operation_backups` shows **Review**:

```text
WARNING: BACKUP_BEFORE_ALLOW_FAILURE is set (migrate): a failed backup before these operations does not stop them.
WARNING: Pre-migrate backup FAILED: pg_dump failed (exit status 1). BACKUP_BEFORE_ALLOW_FAILURE covers migrate, so the migrations run with no backup.
```

### Let one deploy through after a failed backup

The override is for one deploy, when you can't fix the cause right away and
have a backup some other way. You need access to the deployment's
environment variables.

1. Read the `Pre-migrate backup FAILED:` line in the deploy log. If the cause
   is quick to fix (a full disk, a missing volume), fix it and deploy again
   instead.
2. Make sure a backup of the database exists that you could restore from: your
   platform's snapshot, or a cron dump from just now.
3. Set `BACKUP_BEFORE_ALLOW_FAILURE=migrate` and deploy. The log shows the
   two `WARNING:` lines above, then the migrations.
4. Unset the variable and redeploy (or restart) once the deploy is done.
   **Security posture** shows the check as **OK** again.

Setting `BACKUP_BEFORE_MIGRATE=false` instead skips the attempt as well, and
the posture check becomes **Not applicable**. That is the setting for an
installation that backs its database up another way, not for one deploy.

### Take the backup yourself right before a deploy

On a large database the boot's dump can outlast the platform's health check.
Take the backup on the running release instead, and the boot reuses it. You
need a shell on the running container and a `BACKUP_DIR` that the new
container will see (the same volume or host directory).

1. On the node that is serving (the old release):

   ```bash
   bin/backup run --components db --wait
   ```

   It exits `0` once the backup has succeeded
   ([Start a backup and wait for it](backup-cli.md#start-a-backup-and-wait-for-it)).
2. Deploy the new release within `BACKUP_BEFORE_MIGRATE_REUSE_MINUTES` (10 by
   default) of the backup **finishing**. The clock starts at its finish time,
   not at the time in its stamp, so a dump that ran for an hour is still
   fresh. Raise the setting in the new release's environment if the deploy
   takes longer to start.
3. The deploy log reads:

   ```text
   Pre-migrate backup: reusing (finished within BACKUP_BEFORE_MIGRATE_REUSE_MINUTES) 20261128-084000 in BACKUP_DIR, pinned by db/kiln-20261128-084000.keep.
   ```

   and no second dump is taken.

It is reused only when `BACKUP_DIR/manifest.json`, which names the newest
backup, says that backup succeeded and holds one verified dump, and that
dump and its `.sha256` sidecar are on disk at the size recorded. So a backup
written after yours (a media-only one, a cron run) means a new dump at boot.
The backup must also match the new release's encryption setting: plaintext
with encryption off, or encrypted to exactly the keys it names. So the
deploy that turns encryption on, or changes a key, always takes a new dump.
Nothing is re-hashed at boot.

### Reuse instead of a second dump

A boot reuses an existing backup in two cases, checked in this order:

- **(a) A restart of the same deploy.** The status file names a backup
  pinned by an earlier boot whose outcome is `running` or `failed`, written
  within `BACKUP_BEFORE_MIGRATE_TIMEOUT_MINUTES`, of the same database, and
  its dump and sidecar are still on disk. The migrations pending now must be
  some of those it recorded, and nothing may have been applied that it
  didn't expect. So a restart loop, or a boot after a migration that failed
  partway, makes one backup, and the status file keeps naming the backup from
  before the first migration. A status file older than the timeout (a
  release rolled back for a week, then deployed again) is ignored, and a
  fresh dump taken. The log says `reusing (from an earlier boot of this
  deploy)`.
- **(b) A recent backup.** The one `manifest.json` names, as
  [above](#take-the-backup-yourself-right-before-a-deploy), finished within
  `BACKUP_BEFORE_MIGRATE_REUSE_MINUTES`. When the manifest records which
  database it dumped (a pre-migrate backup does), that must be this one. A
  manifest without it (an in-app or cron backup) is accepted: it dumped
  `BACKUP_DATABASE_URL` or the Repo's database, and
  [the check below](#which-database-the-pre-migrate-backup-dumps) has
  already held the first to this database. An earlier pre-migrate backup is
  reused only when the status file names it with exactly the migrations
  pending now. When no status file names it, a fresh dump is taken instead.

**A backup the boot picks is never replaced by a new dump.** The boot uses
that backup, or fails as it would over a fresh dump's marker. The applied
versions don't show that the database is still as it was when the backup was
made: a migration that isn't transactional can have failed partway, or
another server can be migrating right now. A dump taken then is no recovery
point. So when the boot can't rely on the picked backup's `.keep`, it uses
the backup anyway, without a marker of its own, and warns
([When the boot cannot rely on a marker](#when-the-boot-cannot-rely-on-a-marker)).

### Which database the pre-migrate backup dumps

The backup must be of the database the migrations are about to change.
Without `BACKUP_DATABASE_URL` it dumps `DATABASE_URL` when that names the
Repo's database, else a URL rebuilt from the Repo's config, as an in-app
backup does ([connection URLs](#which-database-url-the-backup-tools-accept-2719)).
A Unix-socket Repo has no URL to rebuild, so it needs `BACKUP_DATABASE_URL`;
without it the backup fails with "There is no database URL to back up".

With `BACKUP_DATABASE_URL` set, the dump goes through it, but only after a
check that it reaches the same database. The boot reads
`current_database()`, `pg_postmaster_start_time()` and, when the role may call
it, `system_identifier` from `pg_control_system()`, once on its own
connection and once through `psql` with `BACKUP_DATABASE_URL`:

- With `system_identifier` readable on both, the name and the identifier
  decide. A streaming replica shares its primary's identifier, so a
  `BACKUP_DATABASE_URL` that points at a replica to spare the primary is
  accepted.
- Without it on either side, the name and the server's start time decide.
  A replica started at its own time, so it is blocked, with a message that
  names the fix: `GRANT pg_monitor` to the database role (both
  `BACKUP_DATABASE_URL`'s and the Repo's) so `pg_control_system()` is
  readable, or `BACKUP_BEFORE_ALLOW_FAILURE=migrate` for that deploy.
- Any other difference blocks: "BACKUP_DATABASE_URL reaches a different
  database from the one being migrated …".

So **a deployment with `BACKUP_DATABASE_URL` set needs `psql` in the image**.
The official image has it (`postgresql-client-18`). The check runs `psql`
with the same password handling and TLS as `pg_dump`
([password](#the-database-password-stays-out-of-the-pg_dump-command-line-2726),
[TLS](#how-the-backup-tools-choose-tls-2830)) and gives it a minute to answer.

A pre-migrate `manifest.json` records the database it dumped, which is what
reuse compares:

```json
"database": {"name": "kiln_prod", "postmaster_start": "1764316800.123456", "system_identifier": "7441234567890123456"}
```

`system_identifier` is `null` when the role may not read it. Other writers
(the in-app backup, `backup.sh`) leave the key out, and a release before this
one ignores it.

### The recovery-point marker and the status file

The `.keep` is the [recovery point](#keep-a-backup-as-a-recovery-point) you
can set by hand, made by the boot:

- **It never replaces a file.** A `db/kiln-<stamp>.keep` that is already
  there is never overwritten, and it is deleted only if it is the boot's own
  (below). With one of yours, the status file records `pinned_by_us: false`,
  and the log says the backup is "already pinned by
  db/kiln-<stamp>.keep, which is not this mechanism's and stays".
- **It appears whole.** The boot writes the marker to a temporary file in
  `db/`, gives it a fixed modification time (2000-01-01 UTC) and hard-links
  it into place. If it can't make the link or the temporary file, it creates
  the marker directly, with the same token. A crash can leave a file made
  that way empty.
- **It must be readable.** A marker that can't be created, or can't be read
  back, blocks the boot (`Could not write the .keep marker in BACKUP_DIR
  (…).`), and `BACKUP_BEFORE_ALLOW_FAILURE=migrate` lets it through like any
  other failure. Reading it back is stricter than the first version of this
  backup, which only looked at the file.
- **It is released only when it is the boot's own, and untouched.** After the
  migrations succeed, the marker that the status file records is deleted, but
  only while it still holds exactly the same token and has the recorded
  modification time. One you replaced (another file, a directory) or ran
  `touch` on stays, and the log says how to release it.
- **After a failed migration it stays.** The backup is a recovery point until
  a later boot reuses it ([case (a)](#reuse-instead-of-a-second-dump), within
  the timeout) and its migrations succeed, which releases the marker. A boot
  that takes a fresh dump instead leaves the old marker in place, and only
  you remove it.

**Whose marker it is.** More than one part of Kiln makes `.keep` markers, so
each marker's contents and modification time say whose it is. To read one:

```bash
head -c 100 /var/backups/kiln/db/kiln-20261128-091500.keep; echo
# kiln-keep:v1:pre-migrate:0f3a…   (32 hex digits)
```

| What is there | Whose it is |
|---|---|
| `kiln-keep:v1:pre-migrate:` and 32 hex digits, with the fixed time | The boot that made it. |
| `kiln-keep:v1:hold:` and 32 hex digits, with the fixed time | A [backup hold](#the-marker-a-hold-puts-on-its-backup). |
| Either of those with any other modification time | Yours: `touch` adopts it. The exception is the boot's own marker when the status file recorded that time for it. |
| Just 32 hex digits, whatever its time | A boot of a build of `main` from before this change. No release wrote these. Kiln deletes one only while its inode, device and contents all match what the status file recorded, as that build did. |
| Anything else that starts `kiln-keep:` | A version of Kiln this one doesn't know. It is never taken for yours. |
| Anything else: an empty file, other text, or anything that isn't a regular file | Yours. The exception is an empty file on a reused backup where `BACKUP_DIR` has no hard links: it may be a marker that a stopped boot didn't finish writing. |

Kiln never deletes one of yours. (Kiln reads a marker and then deletes it in
two steps, so one you replace or touch in the microseconds between them can
still go.)

`BACKUP_DIR/.kiln-pre-migrate.json` (`0600`, written atomically) records the
last pre-migrate backup:

| Field | Holds |
|---|---|
| `version` | `1` |
| `stamp` | the backup's stamp |
| `pending` | the migration versions pending when it was taken |
| `applied` | the versions already applied then |
| `outcome` | `running` while the migrations run, then `succeeded` or `failed` |
| `pinned_by_us` | whether the boot created the `.keep` |
| `keep` | that marker's inode, device (major and minor) and token, or `null`. The inode and device count only for a marker that is just 32 hex digits. |
| `keep_mtime` | that marker's modification time (Unix seconds), or `null`. This is normally the fixed one, or the time the file really has when the file system refuses it. When it is missing (an earlier build's status file), a `kiln-keep:v1:pre-migrate:` marker needs the fixed time. |
| `database` | the database it was taken of, as in the manifest |
| `at` | when the file was written (UTC) |

Don't edit it. Deleting it has two effects:

- **Reuse.** Case (a) no longer applies, and case (b) no longer reuses a
  pre-migrate backup. Case (b) can still reuse a recent in-app or cron one.
  If a migration has failed, pin the backup the file names first, because
  nothing then records that the backup is the one to restore.
- **Holds.** The file no longer protects the `.keep` of a
  [hold](#the-marker-a-hold-puts-on-its-backup) that ends.

A status file that can't be written while the backup is being
pinned is a failure; one that can't be updated after the migrations is a
warning.

**Stale claims.** The boot claims its stamp as `backup.sh` does, with a
directory `.claims/<stamp>`, and marks the claim with a `pre-migrate` file
inside. While `pg_dump` runs, the dump's `.partial` and that file are touched
every five minutes. A marked claim older than the timeout (at least 15
minutes) belongs to a boot that was killed mid-dump: the next boot removes it
and its `.partial`. A claim without the mark may be a running `backup.sh`'s,
and is never touched.

### When the boot cannot rely on a marker

You start from a deploy log with two warnings like these, around the line that
says which backup is used:

```text
WARNING: Pre-migrate backup 20261128-084000 can't be pinned: a backup hold for an editor operation owns its .keep, and can remove it. A migration may have changed the database since, so no new backup replaces it, and it stays the one to restore.
Pre-migrate backup: reusing (finished within BACKUP_BEFORE_MIGRATE_REUSE_MINUTES) 20261128-084000 in BACKUP_DIR, with no .keep of this mechanism's.
WARNING: nothing this mechanism owns keeps backup 20261128-084000 from being pruned: a backup hold for an editor operation owns its .keep, and can remove it. To pin it yourself, run `touch BACKUP_DIR/db/kiln-20261128-084000.keep`.
```

The boot goes on and the migrations run. The backup is the one to restore if
they fail, but whatever made its `.keep` can delete it, and the next prune
could then take the backup. A new dump can show the second warning alone,
when its stamp already had a `.keep` that the boot can't rely on.

To pin the backup yourself, you need a shell on the host (or a volume) that
holds `BACKUP_DIR`, as a user who can write to the marker:

1. Find the command in the warning. It depends on the reason:

   | The warning says | Command |
   |---|---|
   | `a backup hold for an editor operation owns its .keep, and can remove it` | `touch BACKUP_DIR/db/kiln-<stamp>.keep` |
   | `its .keep is a pre-migrate backup's, and the boot that made it can remove it` (reuse case (b)) | `echo keep > BACKUP_DIR/db/kiln-<stamp>.keep` |
   | `its .keep was made by a version of Kiln this one doesn't know` | `echo keep > …`, as above |
   | `its .keep can't be read (permission denied)` | Fix the permissions first, then `echo keep > …` |
   | `its .keep keeps changing` | `echo keep > …` |
   | `its .keep is empty, and BACKUP_DIR has no hard links, so it may be one a stopped boot didn't finish writing` | `echo keep > …` |

2. If the reason is that the file can't be read, make it readable to the user
   the app runs as (`nobody` in the image), for example with
   `chown nobody`. Until the app can read the file, it can't tell that it is
   yours, and the next boot warns again.
3. Run the command with your own directory in place of `BACKUP_DIR`:

   ```bash
   touch /var/backups/kiln/db/kiln-20261128-084000.keep
   ```

   Either command makes the marker yours, so Kiln never deletes it:
   - **`touch`** changes only the modification time, so the marker still holds
     the hold's token. Use it for a hold's marker, because a claim still in
     progress looks for that token.
   - **`echo keep >`** replaces the contents. Use it for the rest: `touch`
     doesn't change who owns a marker that is just 32 hex digits, one from an
     unknown version of Kiln, or an empty file without hard links.

   The next boot that reuses this backup no longer warns.
4. Delete the marker once neither a restore nor a hold needs the backup
   ([how to tell](#delete-a-marker-a-hold-left-behind)).

If you don't pin it, the log after the migrations says "it had no .keep of
this mechanism's, so there is none to release". If the migrations fail, the
`Migrations FAILED.` line says "but this mechanism has no .keep on it. Run
`…` now, or it can be pruned." Run that command **before anything else**.

**What protects a hold's marker meanwhile.** While the status file names the
backup with any outcome but `succeeded`, or can't be read, Kiln doesn't
remove the hold's `.keep`. The marker can still go in two cases:

- **In the short gap** between the boot looking at the marker and writing the
  status file.
- **After a later boot records another backup**, reused or new. The status
  file then no longer names the first one, and its hold's marker can go when
  the hold ends. Pin the first backup yourself if you may still restore it.

**On a file system that doesn't keep the fixed time**, a boot that dies before
it writes the status file leaves a marker that reads as yours. It stays until
you delete it, and a later boot that reuses the backup relies on it without
a warning.

### When BACKUP_DIR does not survive a restart

When `BACKUP_DIR` is on the same file system as `/`, the backup is still
taken and pinned, with a warning:

```text
WARNING: BACKUP_DIR is on the same file system as /. In a container (Fly, Render, a plain docker run) that is the image's own layer, and this backup is lost at the next restart or deploy. Mount a volume at BACKUP_DIR, or set BACKUP_BEFORE_MIGRATE=false.
```

The default `/var/backups/kiln` is in the image, so this is every deployment
that hasn't mounted a volume there, the one-click templates included
([deploy-platforms.md](deploy-platforms.md#backups)). A backup lost at the
next restart is no recovery point.

**The free-space estimate** for the dump is the newest earlier dump's size.
With none (the first backup into an empty `BACKUP_DIR`) it is the size of the
tables' data, heap and TOAST (`pg_table_size()` over every table and
materialized view), which leaves out the indexes a dump doesn't contain. That
still overstates a compressed dump, so a first backup that would fit can be
refused; `BACKUP_FREE_SPACE_CHECK=false` is the way past it.

### Restore after a failed migration

You start from a boot whose log ends in `Migrations FAILED.` and names the
backup. You need a shell on the host (or a volume) that holds `BACKUP_DIR`.
If that line says "this mechanism has no .keep on it", run the command it
prints first: until you do, a prune can delete the backup.

1. **Stop the app.** Each restart runs the migrations again. Within the
   timeout it reuses the same backup rather than dumping the half-migrated
   database, but it applies whatever it can on top.
2. **Check the backup** (optional). With the app stopped, in the release
   directory:

   ```bash
   bin/backup preflight 20261128-091500 --components db
   ```

   It checks the dump in `BACKUP_DIR` against its sidecar (a pre-migrate
   backup may have no row in History yet) and reads the dump's migration
   versions, without a restore. It is designed not to change anything. Read
   its **Backup** section: the command exits `1` whenever it couldn't read
   the database, even for a good dump
   ([Without the database](backup-cli.md#without-the-database)).
   For an [encrypted backup](#encrypted-backup-files) (the `Migrations
   FAILED.` line names a `.dump.age` file) a server in recipient mode holds
   no key: add `--identity-file <absolute path to the offline key>`.
3. **Choose a direction.** A release that fixes the migration rolls forward
   from where the database is, and its boot reuses the backup (case (a)) if
   it comes within the timeout. To go back instead, restore the dump and
   deploy the previous image. Prefer a new database that no Kiln server can
   reach until the restore has succeeded, then point the previous image at
   it; tables a newer migration added can also make `--clean` fail on the
   old one:

   ```bash
   RESTORE_DATABASE_URL="postgres://kiln@db/kiln_prod_restored" \
   RESTORE_KEEP_ACCOUNTS=1 \
     ./scripts/restore.sh db /var/backups/kiln/db/kiln-db-20261128-091500.dump
   ```

   For an encrypted dump, name the `.dump.age` file and add
   `RESTORE_IDENTITY_FILE=<your key file>`
   ([Restoring an encrypted backup](#restoring-an-encrypted-backup)). In
   recipient mode that is the offline key, so have it within reach before
   you deploy a release with migrations.

   Like every database restore, it ends the sessions, sign-in links, API
   keys and invitations stored in the target, so everyone signs in again
   afterwards. `RESTORE_KEEP_ACCOUNTS=1` leaves the accounts as they were:
   this is a routine rollback, and a previous image older than the hold
   must not serve a database whose accounts are held
   ([Restore without holding accounts](#restore-without-holding-accounts)).
   If the previous image already has the hold, or you have reason to
   distrust the accounts, use `RESTORE_KEEP_ADMIN=<an admin's email>`
   instead. The restore runbook below covers the checksum check, what
   `restore.sh` asks before it overwrites, its exit codes and the account
   review. Before you start the previous image, read
   [Rolling back after a database restore](releasing.md#rolling-back-after-a-database-restore).
4. **Release the marker** once neither a restore nor a backup hold needs the
   backup. If the marker starts with `kiln-keep:v1:hold:`, follow
   [Delete a marker a hold left behind](#delete-a-marker-a-hold-left-behind)
   first.

   ```bash
   rm /var/backups/kiln/db/kiln-20261128-091500.keep
   ```

### When the pre-migrate backup goes wrong

| The deploy log says | What it means |
|---|---|
| `pg_dump failed (exit status 1).`, with `pg_dump said: … server version mismatch` | The server's major version is newer than the image's `pg_dump` (for example a Postgres 19 server against the image's `postgresql-client-18`). Build an image with a client at least as new as the server ([client tools](#it-needs-the-client-tools-in-the-image)), or set `BACKUP_BEFORE_MIGRATE=false` and back up another way. |
| `Could not write db/ in BACKUP_DIR (read-only file system).` | `BACKUP_DIR` can't be written: a read-only root file system (Kubernetes `readOnlyRootFilesystem: true`) with no volume at `BACKUP_DIR`. Mount a writable volume there, or set `BACKUP_BEFORE_MIGRATE=false`. `permission denied` instead: the directory isn't writable by `nobody`. |
| `Not enough free space in BACKUP_DIR for the database dump: … free, about … needed.` | Free space, point `BACKUP_DIR` at a larger disk, or set `BACKUP_FREE_SPACE_CHECK=false` (the estimate overstates a first dump, [above](#when-backup_dir-does-not-survive-a-restart)). |
| `pg_dump did not finish within BACKUP_BEFORE_MIGRATE_TIMEOUT_MINUTES (60 min) and was stopped.` | Raise the limit, or [take the backup before the deploy](#take-the-backup-yourself-right-before-a-deploy). |
| `Encrypting the dump did not finish within BACKUP_BEFORE_MIGRATE_TIMEOUT_MINUTES …`, `Could not encrypt kiln-db-<stamp>.dump …`, or a sentence that names a `BACKUP_ENCRYPTION_…` variable | Backup encryption is on and the dump could not be encrypted, so none was kept ([When encryption stops a backup](#when-encryption-stops-a-backup)). |
| `Another server's pre-migrate backup held the lock for longer than BACKUP_BEFORE_MIGRATE_TIMEOUT_MINUTES (60 min).` | Another booting server is still taking its backup. Once it has finished, restart or deploy again: this boot then finds the migrations applied, or reuses that backup. |
| `pg_dump waited longer than BACKUP_LOCK_WAIT_SECONDS for a table lock and gave up: another session held a conflicting lock.` | A long transaction or `VACUUM FULL` held a table ([lock waits](#when-pg_dump-waits-for-a-table-lock-2844)). |
| `pg_dump is not installed here (or not on PATH).` (or `pg_restore`, `psql`) | A custom image without the client tools. The `psql` line appears only with `BACKUP_DATABASE_URL` set. |
| `BACKUP_DATABASE_URL reaches a different database from the one being migrated …` | Point it at the Repo's database, or unset it. |
| `BACKUP_DATABASE_URL names the database being migrated, but on a server that started at another time (a replica, most likely) …` | `GRANT pg_monitor` to the role of both connections, or set `BACKUP_BEFORE_ALLOW_FAILURE=migrate` for this deploy. |
| `psql could not check which database BACKUP_DATABASE_URL reaches (exit status …), so the backup was not taken through it.` | `psql` could not connect with `BACKUP_DATABASE_URL`: check the host, credentials and TLS. |
| `Could not write the .keep marker in BACKUP_DIR (…).` | The marker couldn't be created in `db/`, or couldn't be read back. The reason is in brackets. Check that `db/` is writable, that the app's user can read the files it makes there, and that nothing else deletes or replaces them. |
| `WARNING: Pre-migrate backup … can't be pinned: …` or `WARNING: nothing this mechanism owns keeps backup … from being pruned: …` | The boot goes on, but it doesn't rely on the backup's `.keep`. [Pin the backup yourself](#when-the-boot-cannot-rely-on-a-marker). |
| The pod is killed during the dump, with no `FAILED` line | The startup or liveness probe ran out while `pg_dump` ran. Each restart starts the dump again, so it never converges. Raise the probe's budget, or [take the backup before the deploy](#take-the-backup-yourself-right-before-a-deploy), or set `BACKUP_BEFORE_MIGRATE=false`. `BACKUP_BEFORE_ALLOW_FAILURE=migrate` alone does not help, since the dump is still tried; it helps only with `BACKUP_BEFORE_MIGRATE_TIMEOUT_MINUTES` set below the probe's budget, so the dump is stopped and its failure let through. |

<a id="backups-before-an-editor-operation"></a>

### Backups before an editor operation

Empty trash, and deleting a form that has submissions, delete data that only
a restore brings back. Each now takes a backup of the database first, keeps
it out of retention until the operation has succeeded, and **does nothing if
the backup fails** (#2228). The design is in
[ADR 0111](decisions/0111-an-editor-operation-runs-in-a-one-attempt-job-that-holds-its-backup-and-a-hold-it-wont-claim-ends-refused.md).

#### Empty the trash

You need to be an admin of the site.

1. Open **Trash** (`/editor/trash`) and click **Empty trash**.
2. Confirm "Permanently delete everything in the trash? This can't be undone
   here. A backup of the database is taken first (unless backups are off),
   and restoring it is the only way back."
3. The page says "Emptying the trash after a backup. This page updates when
   it's done; you can leave it." A banner reads "Empty trash is waiting for a
   backup of the database. Nothing is deleted until the backup is ready, and
   the trash is left as it is if the backup fails." **Empty trash** is gone
   until it ends, on this page and on any other opened meanwhile.
4. When the backup is ready the banner reads "The backup is ready. Emptying
   the trash now…", then the list reloads with "Permanently deleted N".

What is deleted is what was in the trash when you confirmed, and was trashed
before the backup started (a minute's margin for clocks): something trashed
while it waits stays in the trash.

If the trash was already empty, nothing is backed up. If backups are off
here (`BACKUP_ENABLED=false` or `BACKUP_BEFORE_EMPTY_TRASH=false`) the trash
is emptied at once, as before, and the server logs a warning.

#### Delete a form that has submissions

You need to be an admin of the site. A form with no submissions is deleted
at once, as before.

1. Open **Forms** (`/editor/forms`) and click **Delete** on the form.
2. Confirm "Delete NAME and all its submissions? It stops taking submissions
   now, and is deleted once a backup of the database is ready (unless backups
   are off here)."
3. The form is **closed to new submissions at once**, and reads **Deleting
   after a backup…**. Its **Delete** button is gone until it ends.
4. Once the backup is ready the form and its submissions are deleted, and the
   page says "Form deleted."

If the backup doesn't happen, the form is opened again (when it was open
before) and nothing is deleted. A submission that arrived after the backup
started, before the form was closed, means that backup doesn't have it:
that hold is refused, and another backup is taken.

#### When it doesn't happen

The page says "The trash was not emptied: REASON" or "The form was not
deleted: REASON", with one sentence that names the cause and any variable to
change, never a path. Nothing was deleted. The usual causes:

| The sentence says | What to do |
|---|---|
| a backup failure (`pg_dump` missing, no space, …) | Fix it as for any backup ([In-app backups](#in-app-backups-484)), then try again. |
| three operations are already waiting for a backup | Try again when one has finished. |
| the database couldn't be read | Try again. Kiln couldn't tell whether the same operation is already waiting, so it queued nothing, and a form stays open. |
| "already in progress" | That Empty trash, or that form's delete, is already waiting. |
| three backups were taken for it and none could be held | Look at the Backups page and the server log for why. |
| the backup took longer than 2 hours | Try again once backups are quicker, or take one yourself first: a backup that finished within `BACKUP_BEFORE_<OP>_REUSE_MINUTES` is held instead of a new one. |
| the admin who asked isn't an admin of the site any more | Ask an admin to do it. |

To let one through without a backup, set `BACKUP_BEFORE_ALLOW_FAILURE` to
`empty_trash`, `delete_form` or `all` and restart. The backup is still tried;
only its failure is let through, with a warning in the log.

"Emptying the trash stopped part-way" (or "Deleting the form failed") means
the deletion itself failed after the backup was held. Some of it may be
deleted. The backup is kept until a platform admin
[releases its hold](#release-a-hold).

If it adds "and no backup is kept for it", the deletion ran without a held
backup (backups were off for it, or `BACKUP_BEFORE_ALLOW_FAILURE` let it
through), so there is no hold to release. Check what is left before you ask
again.

#### How it runs

The request queues one job in the `backup_operations` queue (3 at a time).
The job takes the backup, waits for it in the same attempt for up to 2 hours
in all, holds it, asks again that the person is still an admin of the site,
deletes as that person, through the same permissions as before, and ends the
hold. Closing the page doesn't stop it.

- **One attempt.** The job is never retried, and one that starts more than
  10 minutes after it was queued does nothing. So **restoring a backup never
  repeats the deletion**: every backup that holds the job's hold has the job
  running with its one attempt spent, and a restored running job is
  discarded, not run again.
- **At most 3 backups per operation** (a failed backup, or one whose `.keep`
  couldn't be made, is taken again), and at most 3 operations waiting or
  running at once on the instance.
- **A hold the job won't claim is refused**: it ends as `abandoned` with the
  error `refused:<reason>`, needs no platform admin, and its backup then ages
  out. The Backups page shows "operation refused before it started
  (REASON)". Only this job claims a hold, so a refused hold's operation never
  started.

- **A job killed while it waits** (a deploy restarts the node, or it passes
  its 150-minute limit) deletes nothing and is never run again. Its page
  shows it waiting until 150 minutes after it started, then lets you ask
  again. At the next sweep after that (every 5 minutes,
  [below](#backups-held-before-an-editor-operation)), the page says "The
  operation's job was stopped (a deploy, or its time limit) before it
  deleted anything, so nothing was deleted. Ask again.", and **a form it
  closed is opened again** (#3840), as the admin who asked, when all of
  these hold:
  - no other delete of that form is queued or running. One asked for after
    the first was killed takes over: if it doesn't delete the form either,
    it opens it again. If the database can't say, the form stays closed
    until the next sweep has asked again;
  - that admin is still an admin of the site (and their account exists,
    isn't erased, and isn't held after a restore);
  - the form still exists and is inactive;
  - nobody changed the form after the delete was asked for (its last change
    is no more than a minute after the request).

  Otherwise it **stays closed**, with the reason in the server log ("Form
  … left closed after its delete job … was killed: …"): open it again
  under **Forms → Edit** (**Active**). A job killed while it was deleting
  undoes nothing: its page says part may have been deleted, and its hold
  becomes `operation_failed` with the error `swept:killed` at once.
  With `KILN_BACKUP_HOLD_SWEEP_CRON=false`, nothing reopens the form. Its
  hold, if it had one, is ended by the sweep as usual.

  A sweep handles killed jobs for up to a minute, oldest first. One that
  runs out of time leaves the rest to the next, which goes on where it
  stopped, so jobs it can't settle never keep newer ones waiting.

The per-item **Purge** in the trash, and the nightly purge of old trash, still
delete without a backup. None of this is in JSON:API, GraphQL or MCP: neither
operation has an API path (an API `DELETE` of content moves it to the trash).

A plugin is installed by rebuilding the image and deploying, so the boot's
[pre-migrate backup](#what-a-boot-does-before-it-migrates) is the backup
before it.

### Backups held before an editor operation

A **hold** keeps the backup taken before Empty trash or deleting a form out
of retention until the operation has succeeded (#2228). The design is in
[ADR 0099](decisions/0099-a-pre-operation-backup-is-held-by-a-row-and-a-token-owned-keep.md).

<a id="when-a-hold-keeps-a-backup"></a>

#### When a hold keeps a backup

| The hold's status | What the page calls it | Keeps its backup? |
|---|---|---|
| `waiting` | (not shown: it has no backup yet) | no |
| `ready` | held (operation not started), or held (operation starting) once a claim has begun | yes |
| `running` | held (operation running) | yes |
| `operation_failed` | held (operation failed), [held (outcome unknown)](#when-the-outcome-is-unknown), held (its job was stopped) when its job was killed mid-operation, or held (no end reported) after the 24-hour sweep | yes |
| `succeeded` | operation succeeded | no |
| `backup_failed` | (not shown: it has no backup) | no |
| `abandoned` | operation never started, or operation refused before it started (REASON) when its job refused it | no |
| `released` | released | no |
| one this release doesn't know | held (status from a newer release) | yes |

**While it does,** retention keeps every unit of that stamp, whatever its
age, in every backup directory and on every destination. The reason is
`:pre_operation` in the
[dry run's plan](#keep-a-backup-as-a-recovery-point), or `:recovery_point`
when the backup also has a `.keep` in that directory. Each unit gets a
[`.hold` marker](#the-hold-markers) while it has a data file, so
`backup.sh prune` keeps it too, and it takes no place in a schedule's keep
count. If the holds can't be read, retention deletes nothing
([When retention is skipped or stops](#when-retention-is-skipped-or-stops)).
A backup only ever has one hold. After that hold ends, no other can use it.

**A hold stops keeping its backup when:**

- **its operation succeeds**;
- **its job refuses it** before the operation starts (the admin isn't one
  any more, the backup doesn't cover what is deleted, or its `.keep`
  couldn't be made), so it is `abandoned` with the error `refused:<reason>`;
- **nothing claims it for an hour**, so it is `abandoned`;
- **a platform admin releases it.** This is the only way a failed operation's
  hold ends, except for a late success after 24 hours (below). It never
  expires on its own.

The backup then ages from its own stamp, so one already older than
`BACKUP_KEEP_DAYS` can go at the next prune unless another rule keeps it. A
`.keep` still on it keeps it.

A job moves along holds that nothing else will, every 5 minutes
([`KILN_BACKUP_HOLD_SWEEP_CRON`](environment-variables.md#in-app-backups-484)).
It never asks for a backup, and it never releases a hold:

| What it finds | What it does |
|---|---|
| `waiting`, and its backup is ready | Makes it `ready`. |
| `waiting`, and its backup failed or never came: at once when the backup settled without one, else after 3 hours if nothing is making it | Makes it `backup_failed`. |
| `ready`, never claimed, for an hour | Makes it `abandoned`. |
| `ready`, claimed but not started, an hour after the latest claim began | Makes it `operation_failed` with the error `swept:claim`: **the outcome is unknown**. Only a platform admin can end it. |
| `running`, and its job is over without having ended itself (killed by a deploy or its 150-minute limit, 2 minutes' margin) | At once, makes it `operation_failed` with the error `swept:killed`, and the site's Forms or Trash page says the job was stopped while it was deleting (#3840). A platform admin releases it. |
| `running` for 24 hours | Makes it `operation_failed` with the error `swept:stuck`, so a platform admin can release it. If the operation was only slow and then succeeds, that still ends the hold (after `swept:killed` too). |

It never changes `operation_failed`, or a status it doesn't know. After the
holds, it looks for operations whose job was killed, and reopens a form
whose delete never started
([Backups before an editor operation](#backups-before-an-editor-operation)).
That is the one change it makes as a person: the admin who asked, through
the form's own permissions.

<a id="what-the-backups-page-shows-of-a-hold"></a>

#### What the Backups page shows of a hold

Platform admins only, at `/editor/backups`:

- **Held before an editor operation**, a strip above **History**. It lists
  every hold that keeps a backup now, newest first: the backup's stamp, then
  "Before Empty trash: …" or "Before deleting a form: …" with its state. It
  includes a hold whose backup is on another page of History, or no longer
  in History, so the strip can be the only place to release it. With no
  hold keeping a backup, there is no strip.
- **A badge on the backup's row in History**, with the same words. It is
  yellow while the hold keeps the backup and gray once it has ended, and it
  stays after that. While the hold keeps the backup, the row shows this badge
  instead of **Kept by a schedule**, because a `.hold` doesn't say which it
  is for. A held backup that has a `.keep` also has the **Recovery point**
  badge.
- **The trigger** of a backup taken for one: **Before Empty trash** or
  **Before deleting a form**.
- **Waiting on a backup**, a list above **History** of every site's Empty
  trash and form delete whose job hasn't ended (#3839): the site, "Empty
  trash" or "Deleting the form NAME", where it is (queued, starting,
  waiting for its backup, deleting (backup held)) and when it was queued
  and started. It is read again every 15 seconds while anything is listed.
  A killed job isn't listed. With nothing waiting, there is no list.
- **A notice when the holds can't be read:** "The backups held before an
  editor operation couldn't be read, so this page doesn't show them. Backups
  below may still be held. This goes away once they can be read." The strip
  and the hold badges are then missing, and so is **Kept by a schedule**. It
  doesn't mean that nothing is held. The rest of the page still works.

<a id="release-a-hold"></a>

#### Release a hold

You need to be a platform admin, and the hold must read **held (operation
failed)**, **held (outcome unknown)**, **held (its job was stopped)** or
**held (no end reported)**. No other hold has the button.

1. Find out whether the operation ran, and how far it got: look in the trash
   for Empty trash, or for the form and its submissions. **Always do this when
   the hold reads "held (outcome unknown)"**
   ([below](#when-the-outcome-is-unknown)) or **held (no end reported)**:
   Kiln heard nothing for 24 hours, and the operation may have finished, or
   may still be running. Do it for "held (operation failed)" and "held (its
   job was stopped)" too: the deletion may have got part-way.
2. Decide whether you still need what it deleted. If you do, restore it from
   this backup first, or leave the hold in place.
3. Open **Backups** (`/editor/backups`). Find the backup in **Held before an
   editor operation**, or its row in **History**, and read the sentence beside
   **Release**: why the hold is still there.
4. Click **Release**, and confirm "Release this hold? The backup then ages out
   like any other, and its .keep marker is removed. Keep it if you may still
   need to restore what the operation deleted."
5. The page says "Hold released. The backup now ages out like any other." The
   hold leaves the strip, and its badge in **History** reads "released".

A job then removes the hold's `.keep`
([below](#the-marker-a-hold-puts-on-its-backup)), and the next marker sync
removes its `.hold`, unless something else needs one. The release is recorded in the
[instance security log](security-events.md#the-instance-log) as **Backup hold
released** (`backup_hold_released`), with the stamp and the operation. If it
can't be recorded, nothing is released.

"That hold can't be released." means that it wasn't. Someone else may have
released it, its operation may have succeeded late, you may no longer be a
platform admin, or the release couldn't be saved (see the server log,
[below](#when-a-hold-goes-wrong)). The page shows the holds as they are now.

<a id="when-the-outcome-is-unknown"></a>

#### When the outcome is unknown

**held (outcome unknown)** means that a claim began and never became a
running operation in the hold's row. It happens when:

- **the claim was interrupted.** The node stopped partway, for example.
- **the claim was refused** by a release before this one, and not tried
  again within an hour. For example, a `.keep` of yours was already on the
  backup. The operation didn't run, but the row doesn't record that. This
  release's job refuses such a hold instead (`refused:<reason>`), so it
  ends on its own.
- **the database was restored** to a moment between the claim and the
  operation, so the operation may have run after that.

The page says "starting the operation was interrupted, so Kiln can't tell
whether it ran. Check whether it did (is the trash empty, is the form gone?)
before you release this backup." in all three cases. **Check whether the operation ran before
you release the hold:** look for what it would have deleted. If that is gone,
the backup may be the only copy. A late success never ends this hold. Only
Release does.

#### A status from a newer release

**held (status from a newer release)** appears after a rollback, or on an
older node during a rolling deploy. This release doesn't know what that
status says about the operation, so it keeps the backup and **nothing can
release the hold**, not even a platform admin. Go back to the release that
wrote it, or a later one, and end the hold there.

<a id="the-marker-a-hold-puts-on-its-backup"></a>

#### The marker a hold puts on its backup

Before its operation starts, a hold puts its own `db/kiln-<stamp>.keep` on
the backup, in the directory that holds the backup. Like any recovery point,
it keeps the backup when the hold's row can't: after you restore the held
dump, after a rollback to an older release, and from a `backup.sh` that
predates `.hold`. A hold that is `waiting`, or `ready` and never claimed, has
no marker. Nor has one whose operation the override let start without one, or
whose claim stopped before making it.

**Before the operation starts**, the node with that directory also checks
that the backup is there, once before the marker is made and again with it in
place. Every file recorded for the components the hold asked for must be a
regular file of its recorded size, with a checksum sidecar long enough for
its lines. Nothing is hashed, so this is quick, but it doesn't notice a
change that keeps a file's size. Use `bin/backup verify` for that. Nothing
here stops anyone but retention from deleting the files.

**`BACKUP_DIR` must support hard links and keep a file's modification time.**
Unlike the pre-migrate backup, a hold has no other way to make its marker.
Without those, its claim is refused, and the operation doesn't start unless
the override names it.

**Any other `.keep` on the backup, yours included, blocks the claim**
(`set_taken`). A hold only relies on a file it made itself, since you can
delete yours at any time. Yours isn't changed. Running `touch` on the hold's
own marker doesn't block its claim, because the contents are the same. It
makes the marker yours, so it stays after the hold ends.

**When the hold ends**, a job in the `default` queue removes the marker if it
is exactly the hold's file: the same token and the fixed modification time.
Right before it deletes it, the job checks the pre-migrate status file. It
**leaves the marker while that file names the backup with any outcome but
`succeeded`, or can't be read**, because a boot may be relying on the backup
([When the boot cannot rely on a marker](#when-the-boot-cannot-rely-on-a-marker)).
It tries again every 30 seconds for a day, also when the directory's node is
down or the file or the hold can't be read. Then it gives up with a warning,
and **the marker stays until you delete it**. A leftover marker does no harm:
it only keeps a backup longer.

A refused claim can also leave the hold's marker, which then goes when the
hold ends. A marker made late, after its hold ended, is removed at once. It
stays if the status file names the backup or can't be read, or if the marker
can't be deleted. It also stays if the hold can't be read again, and then it
only goes when the hold ends, if it hasn't already.

A node that stops while it makes a marker can leave
`db/.kiln-keep.<hex>.tmp`. Nothing reads or removes it. Delete it once no
node is booting and no operation is starting.

<a id="delete-a-marker-a-hold-left-behind"></a>

#### Delete a marker a hold left behind

Do this when the server log says that a hold's `.keep` stays until it is
deleted by hand, or after you restored a held dump. The usual cause of the
first is a migration that failed, or a status file that can't be read, for
more than a day after the hold ended. You need a shell on the host that holds
`BACKUP_DIR`, and to be a platform admin to see the Backups page.

1. Check that it is a hold's marker:

   ```bash
   head -c 100 /var/backups/kiln/db/kiln-20261128-084000.keep; echo
   # kiln-keep:v1:hold:…
   ```

   Also look at its time with `ls -l`. If that isn't 2000-01-01 UTC, someone
   may have pinned the backup on purpose: ask before you delete it.
2. **Check that no migration needs the backup.** Read
   `/var/backups/kiln/.kiln-pre-migrate.json`. If it names this stamp with
   `failed` or `running`, the backup is what you would restore. Wait until
   the migrations have succeeded, or you have restored or decided never to.
   If the file can't be read, or it names another backup, look through the
   deploy logs for a `Migrations FAILED.` line that names this stamp.
3. **Check that the hold has ended.** On the Backups page, with no
   "couldn't be read" notice, find the backup's row in **History**. Its badge
   must read "operation succeeded", "operation never started" or "released",
   and the backup must not be in **Held before an editor operation**.
4. **No badge doesn't mean the hold has ended.** If you restored this backup,
   the hold is gone from the page. Its dump was made before the hold was
   ready, so the restored database has no row for the hold, or has it back at
   `waiting` with no backup, which shows no badge and keeps nothing. So a
   Backups page with no holds proves nothing. After a restore, and whenever
   there is no badge, decide it yourself: is everything that the operation
   deleted back, or never going to be needed? If you can't tell, keep the
   marker.
5. If neither a migration nor a hold needs the backup, delete its marker:

   ```bash
   rm /var/backups/kiln/db/kiln-20261128-084000.keep
   ```

   The **Recovery point** badge goes when you reload the Backups page. The
   backup then ages like any other.

If the hold ended less than a day ago, you can fix the cause instead. Once the
status file can be read and names this backup only as `succeeded` (or names
another one, or is gone), the job removes the marker at its next try, about
every 30 seconds.

<a id="what-the-override-lets-through"></a>

#### What the override lets through

`BACKUP_BEFORE_ALLOW_FAILURE` with `empty_trash`, `delete_form` or `all` will
let an operation start in two cases:

- **The backup was refused as soon as it was asked for**, for example because
  there is no `pg_dump`.
- **The marker couldn't be put on the backup.** It couldn't be made, another
  `.keep` is there, the backup's files aren't all there or can't be looked
  at, the pre-migrate status file is in the way, the backup's directory isn't
  known, no node with that directory took the job, or the claim waited too
  long. The hold still keeps the backup, but without a marker.

It doesn't let an operation start when its hold isn't `ready` any more, when
the hold or its History row can't be read, when the token can't be saved, or
when the job that makes the marker ended without saying why. It also lets
an operation run without a hold when its backups failed three times
(*How it runs*, under [Backups before an editor operation](#backups-before-an-editor-operation)).

#### Roll back past backup holds

Holds arrived in v1.16.0. Before you roll back to an earlier release, let any Empty trash or form
delete that is waiting finish (the `backup_operations` queue is empty), and
see [Rolling back past backup holds](releasing.md#rolling-back-past-backup-holds).
Such a release has no `backup_operations` queue: a job left in it
never runs there, and does nothing when it runs again after more than 10
minutes. Its form stays closed until an admin opens it again.

<a id="when-a-hold-goes-wrong"></a>

#### When a hold goes wrong

| The server log says | What it means |
|---|---|
| "Couldn't hold backup `<stamp>` with a .keep before `<operation>` (`<reason>`); the hold stays in place" | The claim was refused and the operation didn't start, unless the override names it. The reasons are below. |
| "Backup `<stamp>` couldn't be held with a .keep (`<reason>`); BACKUP_BEFORE_ALLOW_FAILURE lets `<operation>` go ahead anyway" | The override started the operation. |
| "Backup hold `<id>` (`<operation>`) moved from `<status>` to `<status>`: `<reason>`" | The sweep moved it: `not_started`, `timeout`, `swept:claim` or `swept:stuck`. |
| "Backup hold `<id>` not swept: …" | Its backup couldn't be followed, or its sweep stopped. The next sweep tries again. At info level, "Backup hold `<id>` not swept (…)" is a move that the row refused, usually because something else moved it first. |
| "Backup hold sweep skipped: couldn't read the holds (…)" | Nothing was swept. The next sweep tries again. |
| "Left the .keep of backup hold `<id>` in place: it is no longer the file the hold wrote, or was touched since" | Someone replaced or adopted the marker, so it stays. Delete it when you don't need it. |
| "Left the .keep for backup `<stamp>` in place: its hold (`<id>`) ended, but the pre-migrate status file names that backup or can't be read. It keeps that backup until it is deleted by hand" | A late marker stays. [Delete it](#delete-a-marker-a-hold-left-behind) when nothing needs it. |
| "Left the .keep for backup `<stamp>` in place: couldn't read its hold (`<id>`) again" | The claim was refused. The marker goes when the hold ends. If the hold had already ended, delete the marker by hand. |
| "Couldn't remove the .keep for backup `<stamp>` (`<reason>`) although its hold ended meanwhile; it keeps that backup until it is deleted by hand" | Fix the permissions on `db/`, then delete it. |
| "Gave up removing the .keep of backup hold `<id>` after a day (`<reason>`). It keeps that backup until it is deleted by hand" | `pre_migrate`: the status file was in the way the last time it was checked. `elsewhere`: no node with that directory was up. [Delete the marker](#delete-a-marker-a-hold-left-behind) when nothing needs it. |
| "Backup hold release refused: the backup_hold_released event wasn't recorded (…); hold=`<id>`" | Nothing was released. Fix the security log's write, then release again. |
| "Backup hold `<id>` was not ended: the job that removes its .keep couldn't be queued" | The hold is as it was. Check the job queue, then try again. |

| Reason for a refused claim | What it means |
|---|---|
| `set_taken` | A `.keep` that isn't this hold's is on the backup. |
| `pre_migrate` | The pre-migrate status file names the backup and isn't `succeeded`, or can't be read. |
| `set_missing` | A file is missing, isn't a regular file, has the wrong size or was pruned; or the run doesn't record the backup well enough to tell. |
| `set_unreadable` | A file can't be looked at. |
| `unstable`, `vanished` | Something else keeps making and deleting the marker, or deleted it right after it was made. |
| an error such as `enotsup`, `eacces` or `erofs` | The file system has no hard links or doesn't keep the modification time, or `db/` can't be written. |

Some refusals don't log that first line. `backup_dir_elsewhere` (no node with
the backup's directory took the job) has a line of its own, "Backup hold .keep
pin for backup directory … gave up"
([Jobs left in a directory queue](#jobs-left-in-a-directory-queue)). These are
logged only when the override lets the operation start:

- `no_directory`: the backup's directory isn't known.
- `not_here`: the stamp isn't valid, or the directory's id changed as the
  claim ran.
- `not_queued`: the job for the directory's node couldn't be queued.
- `keep_timeout`: that node didn't answer in time, 15 minutes by default.

#### For developers: holding a backup

`KilnCMS.Backups.Before` has the calls, and
`KilnCMS.Backups.Before.OperationWorker` is the one caller in the app. None of
this is in JSON:API, GraphQL or MCP. This is the order that
`test/kiln_cms/backups/operation_hold_chain_test.exs` runs:

```elixir
alias KilnCMS.Backups.Before

{:ok, hold} = Before.start(:empty_trash, org_id: org_id, detail: 12)
# hold.status == :waiting

{:ok, hold} = Before.resolve(hold)
# :waiting until its backup finishes, then :ready (or :backup_failed)

{:ok, hold} = Before.claim(hold)
# hold.status == :running: run the operation now

{:ok, _hold} = Before.succeed(hold)
# or Before.fail(hold, reason), which keeps the backup until it is released
```

- **`start/2`** takes `:org_id`, `:detail` (a count, never a name),
  `:components` (`[:db]` by default) and `:reuse_minutes` (0 by default,
  which always takes a new backup). It can also answer
  `{:ok, {:skipped, reason}}`, `{:ok, {:overridden, reason}}` or
  `{:error, reason}`.
- **`claim/2`** must be called outside a transaction
  (`{:error, :in_transaction}`). It can wait for another node, so call it from
  a job, never from a LiveView process. `:timeout` is in milliseconds. The
  default is 15 minutes, or `claim_timeout_ms:` under
  `config :kiln_cms, KilnCMS.Backups.Before`. Run the operation only after
  `{:ok, hold}`. A refused claim leaves the hold `ready`, so it can be claimed
  again, but an hour after the latest claim began the sweep makes it
  `swept:claim`.
- **`fail/2`** records only the kind of `reason`, never its text.
- **`refuse/2`** ends a `ready` hold whose operation won't start, as
  `abandoned` with `refused:<kind>`, and queues its `.keep`'s removal. Only
  the `:backups` system actor may call it. `start/2` also takes
  `:operation_ref`, which ties the holds of one operation together.
- **`Backups.list_org_backup_operation_holds/2`** gives an admin of a site
  that site's latest 50 holds, with only each one's id, status, stamp and
  operation. No screen uses it yet.

## Restore runbook (full loss → serving)

Scenario: the VPS is gone; you have off-site dumps + media archives and the
env snapshot. Order matters.

The list of [destinations added in the app](#send-backups-to-several-destinations)
is in the database you are about to restore, so it can't tell you where the
backups are. Work from the copy you kept outside Kiln
([Keep destination credentials outside Kiln](#keep-destination-credentials-outside-kiln)).

1. **Provision Postgres** (same major version, with the `vector`, `pg_trgm`,
   `citext` extensions available — the dump creates them, the server just needs
   the packages).
2. **Fetch the newest verified dump** from the off-site remote:
   `rclone copy r2:kiln-backups/db/<newest>.dump .`
   Every destination lays files out as `BACKUP_DIR` does, `db/` and
   `media/` under its own place, so from one added in the app:
   - an **Rclone remote** destination: the same command with its remote name
     and path, `rclone copy nas:kiln-backups/site/db/<newest>.dump .`, with
     rclone configured for that remote again;
   - a **Directory on this server** destination (a NAS share, a second
     disk, mounted on the new host): `cp /mnt/nas/kiln/db/<newest>.dump .`
   - an **S3-compatible storage** destination: any S3 client, with the
     endpoint, bucket, prefix and a key you kept, for example
     `aws s3 cp s3://kiln-backups/kiln/site/db/<newest>.dump . --endpoint-url https://s3.eu-west-1.amazonaws.com`.

   Take the backup's `kiln-db-<stamp>.sha256` with it, into the same
   directory as the dump and under its own name: `restore.sh` checks the
   dump against it in the next step. A destination that was failing lacks
   the newest backups, so list each one
   (`rclone lsf nas:kiln-backups/site/db/`, `ls /mnt/nas/kiln/db/`,
   `aws s3 ls s3://kiln-backups/kiln/site/db/`) and take
   the newest stamp that has both its dump and its `.sha256`.

   **An encrypted backup** has `.age` at the end of each file name
   (`kiln-db-<stamp>.dump.age`): fetch it the same way, with its sidecar,
   under its own name. Restoring it needs `age` 1.3 or later on this host
   and the key it was encrypted to, which you keep outside Kiln
   ([Restoring an encrypted backup](#restoring-an-encrypted-backup)).
3. **Restore the database** into a new, empty database that no Kiln server,
   worker or other app can reach yet
   ([why](#restore-into-a-new-database-or-in-place)). If the release is
   already installed on the new host and the files are in its `BACKUP_DIR`
   (the dump and its `.sha256` in `db/`, the media set and its `.sha256` in
   `media/`), `bin/backup preflight <stamp>` checks them first. It restores
   nothing, needs no database for a stamp, and exits `1` without one, so
   read its **Backup** section
   ([Check a backup before a restore](backup-cli.md#check-a-backup-before-a-restore)).
   Then:
   ```bash
   RESTORE_DATABASE_URL=postgres://…/kiln_prod \
   RESTORE_KEEP_ADMIN=you@example.com \
     ./scripts/restore.sh db kiln-db-<stamp>.dump
   ```
   `RESTORE_KEEP_ADMIN` is the email of one platform admin in the backup
   whose account you trust: it stays usable, and every other staff account
   is held until that admin approves it
   ([who is held](#what-a-database-restore-ends-and-what-it-does-not)). The
   account's own role must be admin: a temporary admin grant, or admin of a
   site only, does not count. `db` refuses to start without it, unless you
   set `RESTORE_KEEP_ACCOUNTS=1` instead, which holds nobody and is only for
   a routine restore ([below](#restore-without-holding-accounts)).
   `RESTORE_KEEP_ADMIN` needs `psql` 15 or later on the host.

   Expect `==> Verifying checksum from kiln-db-<stamp>.sha256` and
   `kiln-db-<stamp>.dump: OK` first (#2877), then the prompt to type the
   database name (it says that every staff account but the one you named
   will be held), then a banner saying not to serve the database yet, then
   `==> pg_restore kiln-db-<stamp>.dump → kiln_prod`, then the lines that end
   the stored access, `==> Holding staff accounts (every one but the kept
   admin)`, and the check, which ends with a count:

   ```text
   ==> Checking that none is left
       checked: tokens=0 api_keys=0 invitations=0 updater_credentials=0 upgrade_requests=0 migration=1 unheld_staff=0 held_passkeys=0 keeper=1
       held: 4 accounts
   ```

   The checksum check runs before the prompt and
   before anything touches the database, so a damaged dump stops there with
   "nothing was restored". The dump must keep its `kiln-db-<stamp>.dump`
   name, and a symlink to it must too: the sidecar is looked for next to the
   path you give, by that name. With no sidecar, `restore.sh` prints a
   warning and restores anyway (a dump from before checksums has none),
   unless `RESTORE_REQUIRE_CHECKSUM=1` is set.
   `restore.sh` uses the host's `pg_restore`: for a dump the app took, whose
   image ships `postgresql-client-18` (#3529), use `pg_restore` 18 or newer,
   since an older one may refuse a newer dump's format.

   For an encrypted dump, add `RESTORE_IDENTITY_FILE=<your key file>` to
   the command and give it the `.dump.age` file. After the checksum line it
   prints `==> Decrypting kiln-db-<stamp>.dump.age to check it (key from
   RESTORE_IDENTITY_FILE)`, and a wrong key or a damaged file stops there,
   before the prompt. `bin/backup preflight` checks an encrypted component
   only with a key: add `--identity-file <absolute path to your key file>`
   (the release's user must be able to read it), or it blocks the component
   as `encrypted`. See
   [Check an encrypted backup before you restore it](#check-an-encrypted-backup-before-you-restore-it)
   and
   [Restoring an encrypted backup](#restoring-an-encrypted-backup).

   **Carry on only when the script exits 0 and its last line is exactly
   `KILN_RESTORE_ACCESS_STATUS=ended-held-and-checked`** (or, with
   `RESTORE_KEEP_ACCOUNTS=1`, `KILN_RESTORE_ACCESS_STATUS=ended-and-checked-accounts-kept`).
   Any other result means
   the database must not be served yet:
   [Exit codes and the status line](#exit-codes-and-the-status-line) says
   what each one means and what to do. What else can go wrong is under
   [What can go wrong when restoring a dump](#what-can-go-wrong-when-restoring-a-dump).
4. **Restore media.** Local adapter: fetch the whole media set for the stamp
   (every `kiln-media-<stamp>*` file, plus its `.sha256` sidecar) into one
   directory, then run `RESTORE_MEDIA_DIR=/data/kiln/uploads
   ./scripts/restore.sh media kiln-media-<stamp>.part01.tar.gz` (or the legacy
   `kiln-media-<stamp>.tar.gz`) and mount that path into the container at the
   uploads root. The other parts are found automatically; see
   [the multi-part runbook](#restore-a-media-set-that-has-several-parts). S3
   adapter: nothing to do (or promote the replica bucket) — just set the `S3_*`
   env. The newest media set need not share the dump's stamp: a database-only
   or media-only backup
   ([above](#back-up-only-the-database-or-only-the-media)) has files of one
   kind only, so pick the newest verified set of each kind. An encrypted
   set (`kiln-media-<stamp>.part01.tar.gz.age`, …) restores the same way
   with `RESTORE_IDENTITY_FILE` set, and every part is decrypted and
   checked before any is extracted.
5. **Recreate the app in Coolify** from the env snapshot — **the same
   `SECRET_KEY_BASE`** (see above), `DATABASE_URL`, storage/OIDC/SMTP vars —
   and deploy. Boot runs `bin/migrate`, which also catches the dump up to a
   newer image's schema. Deploy the release whose `restore.sh` you used, or
   a later one: a release older than the hold (v1.14.1 or earlier) would let
   held accounts back in by sign-in link and single sign-on
   ([Rolling back after a database restore](releasing.md#rolling-back-after-a-database-restore)).
   The restored database holds the in-app backup schedules as they were when
   the dump was taken, and each enabled one fires its latest window within a
   minute of the app starting
   ([Restoring the database brings back the schedules](#restoring-the-database-brings-back-the-schedules)).
   Set `KILN_BACKUP_SCHEDULER_CRON=false` for the first boot if that backup
   is unwanted.
6. **Verify** (the same checks the drill runs, plus app-level), with the
   site still closed to the public:
   - sign in as the admin you kept, and
     [approve the held accounts](#approve-the-held-accounts-before-reopening)
     you trust before anyone else can sign in
   - sign in; content list renders; a published page serves publicly
   - media renders (an image URL resolves)
   - `/editor/mail` still shows the DKIM key (proves `SECRET_KEY_BASE` matched)
   - Oban queues draining (`/editor` dashboards), webhooks intentionally
     **re-enabled only when you're sure** this instance should notify consumers
7. **Re-point DNS / SSL** via Coolify.

Partial-loss variants: single-table mishaps can restore selectively
(`pg_restore --table=…` from the same `-Fc` dump into a scratch DB, then copy
rows over); content-level mistakes usually don't need backups at all — prefer
in-app version restore / trash first. Never copy rows of `tokens`,
`api_keys`, `invitations`, `updater_credentials` or `upgrade_requests` from
a dump into a live database: they are the
sessions, sign-in links, API keys, invitations, updater credentials and
upgrade requests of the moment the backup
was taken. If any were copied, stop every Kiln server and run
[`restore.sh end-access`](#end-the-access-in-a-database-restored-another-way)
on that database.

### Restore into a new database, or in place

`restore.sh db` loads the dump with one ordinary `pg_restore`, then ends the
access the dump brought back. Between the two, and for as long as a restore
that was interrupted has not been finished with `end-access`, the database
holds the sessions, sign-in links, API keys and invitations that were live
when the backup was taken. A Kiln server, a worker or any other app that can
reach the database during that time may accept them. The script can't see or
stop those connections, so:

- **Restore into a new database that nothing can reach yet** (the
  recommended way). Create it, restore into it, and point Kiln's
  `DATABASE_URL` at it only once the script has succeeded. If the restore
  stops part way, drop that database and start again in a new one. The old
  database is untouched, so it stays available to go back to.
- **Restore in place only in an emergency.** Stop every Kiln server, worker
  and scheduler that uses the database first (on Compose, start only
  Postgres), keep them stopped until the script has succeeded, and expect
  `--clean` to drop the existing objects. Once the load has started, the old
  database is gone whatever happens next: the script ends the access in
  whatever is there, even if the load fails before it has written anything.

`restore.sh` creates the database on the server the URL names, connecting
through its `postgres` database and then `template1`, with the password passed
only in `PGPASSWORD`. A role without `CREATEDB` skips that step: create the
database on that server yourself first. Releases up to 1.14 ran `createdb`
against libpq's default server instead
([#3329](https://github.com/The-Verscienta/kiln_cms/issues/3329)).

### What a database restore ends, and what it does not

After the load, whatever it returned, `restore.sh db` (and `drill`) ends the
stored access in the target, one table at a time, each in its own
transaction, and then, unless `RESTORE_KEEP_ACCOUNTS=1`, holds the staff
accounts in a transaction of its own:

| Table | What changes | What stays |
|---|---|---|
| `tokens` | Every row whose purpose is not already `revocation` is marked `revocation`: browser sessions, API bearer tokens, remember-me cookies, password-reset, magic-link, confirmation and unlock links, the short-lived sign-in token, held two-factor sign-ins, and any purpose a plugin uses | Every row. Earlier revocations and the records of spent two-factor sign-ins are unchanged |
| `api_keys` | Every key not yet revoked is revoked, at the time of the restore (UTC) | Every row, its hash, scope, expiry and rotation history; earlier revocations keep their time |
| `invitations` | Every invitation still open, or expired less than an hour ago, gets an expiry a day in the past | Every row. Inviting the same address again sends a new link |
| `updater_credentials` | Every credential of the updater ([ADR 0121](decisions/0121-a-running-kiln-only-asks-for-an-upgrade-and-an-updater-outside-it-verifies-the-signed-release-and-swaps-the-image.md)) not yet revoked is revoked, at the time of the restore (UTC), expired or not | Every row, its hash, networks and expiry; earlier revocations keep their time |
| `upgrade_requests` | Every upgrade request that has not ended (pending or claimed, whether or not its time has run out) is marked `expired` | Every row, with its target version, claim and times; a request already cancelled, closed or expired stays as it ended. Upgrade reports are not touched |
| `users` | Each staff account except the admin `RESTORE_KEEP_ADMIN` names is **held**: its password hash is replaced with `!kiln-restore-held:<UTC time>`, which no password matches | Every row. Role, temporary grants, audiences, authenticator app, recovery codes and every other column. An account already held in the backup keeps its hold and its time |
| `passkeys` | Every passkey of a held account is deleted | Every other account's passkeys |

The five access tables lose no row; the held accounts' passkeys are the
only rows deleted. Only these tables in the `public` schema are touched; a
table of the same name in another schema is not Kiln's and is left alone. A
dump from before API keys, invitations, passkeys or one-button upgrades
existed has no such table, and the script reports it as absent. If
`public.tokens` is missing, the target is not a Kiln database: the other
four are still ended, and the run fails. No table, column or extension is
created.

A restore ends every upgrade request that is not already cancelled, expired
or closed.

**Why the upgrade tables.** A credential revoked since the backup would work
again, and a request cancelled since would be open again for the updater to
claim, so both are ended like a key. After a restore, create a new
credential for the updater and ask for the upgrade again if it is still
wanted. No security event is written for these: the restored database's
log is the backup's.

**Who is held.** An account is staff, and so held, when any of these is
true of it in the restored database:

- its own role is admin or editor;
- it has a temporary admin or editor grant that has not expired;
- it has an active site membership whose role, or unexpired temporary
  grant, is admin or editor;
- it has an active site membership with a read audience other than
  `public` that no membership tier in any site's billing claims. Audiences a
  tier claims are what paying subscribers get, and holding every subscriber
  after each restore would lock out the readers;
- it has no membership but has audiences on the account itself (the legacy
  column, which the app moves onto a membership after each deploy), under
  the same rule.

Erased accounts are not held. A membership that isn't active (a
registration awaiting approval, or a rejected one) doesn't count, since it
grants nothing. Editable types, field grants and
custom roles don't count either: they only narrow what an editor tier
allows. A dump from an older release that lacks some of these columns is
held by the ones it has.

The one account `RESTORE_KEEP_ADMIN` names is not held. It must be exactly
one account with that email (compared without regard to case) whose own
role is admin, that is not erased, and that was not already held in the
backup.

A held account can't sign in by any route until a platform admin approves
it; its roles and memberships stay as they were, so `/setup` stays closed.
What that means in the console is in
[Approve accounts held after a restore](account-administration.md#approve-accounts-held-after-a-restore).

A separate check then connects again and confirms that every table Kiln
needs is there, that its first authentication migration is recorded, that
nothing in the five access tables is still live, that no staff account but
the kept admin is unheld, that no held account has a passkey left, and that
the kept admin is still exactly one usable admin. It prints only counts,
never a row: not even the kept admin's email.

**What it still doesn't change.** Authenticator apps, recovery codes, single
sign-on links, roles, memberships and grants come back from the backup as
they were, for held accounts too. Accounts that aren't staff, such as
subscribers whose audiences come from a membership tier, keep their
passwords and passkeys. Plugin and overlay tables are not touched
either: review any credentials they store
([Approve the held accounts before reopening](#approve-the-held-accounts-before-reopening)).
The keys that sign published content come back as they were too. If you rotated the
ML-DSA-65 one since the backup, the old key is active again and the new one is gone:
follow [After you restore an older database](provenance.md#after-you-restore-an-older-database).
If Kiln generated your RSA key and the backup is from 1.18.1 or earlier, or from before
you accepted that key, Kiln refuses the key until you accept it again
(step 8 [below](#approve-the-held-accounts-before-reopening)).

Every connection the script makes uses `--no-password`: a password that the
URL, `PGPASSWORD` or `~/.pgpass` doesn't supply is an error before anything
changes, never a prompt part way through. A `key=value` connection string
must name its database with one unquoted `dbname=`, and before it changes
anything the script checks that the server it reached reports exactly the
database the URL names. Use a direct connection to the primary, not a
transaction pooler or a replica.

### Background work restored with the database

The job queue (`oban_jobs`) is a table like any other, so a restore brings
back every job that was waiting when the backup was taken, along with the
content and release schedules. All of it runs as soon as the app starts,
even while the site is still closed to the public. A held account keeps its
role, so the hold is checked again where it matters: whenever a job is about
to reach a held account, or to act as one.

**What a held account no longer gets**, until a platform admin approves it:

- **Mail.** Mail queued for a held account (a password-reset link, a
  notification, a task reminder, a backup report) is dropped when its job
  runs, not kept for later: it was written for whoever had the account when
  the backup was made. The job completes, and doesn't show as a delivery
  failure on `/editor/mail`. The email the approval sends goes out after the
  hold is lifted, so it is delivered.
- **Push notifications.** A queued push to a held account's devices is not
  sent. The devices stay registered, and get pushes again once the account
  is approved.
- **In-app notices and mentions.** No bell or inbox entries. A held account
  isn't suggested when someone types `@` in a comment, and a mention of it
  notifies nobody.
- **Notices sent to a list of admins.** Review requests, new registrations,
  webhook failing or switched-off notices (bell and email), lost retraction
  notices, security alerts, reused API key alerts and backup reports all
  leave held accounts out. A site whose own admins are all held sends its
  security alerts to the platform admins, as a site with no admins of its
  own does.
- **Tasks from automation rules.** A `create_task` rule passes over a held
  author and assigns the task to the rule's configured assignee instead. If
  that account is held too, or isn't an editor on the site, no task is
  created.

**A queued slug regeneration is canceled.** A run started on **Slugs**
(`/editor/slugs`) goes ahead only if the admin who started it still exists,
is not erased or held, and is still an admin of that site. Otherwise it
renames nothing, and the page shows "Slug regeneration was canceled before
renaming anything: the account that started it can no longer run it here."
Start it again as an admin who can sign in. "Slug regeneration could not
start, and nothing was renamed. Try again." means the job couldn't read the
account (a database error), not that the account was refused.

**What is not changed:**

- **A held account keeps its roles.** Accounts (`/editor/accounts`) still
  shows them, and the account can still be chosen in a person (`:user`)
  field and in the task assignee pickers. It just can't sign in, or be
  notified, until it is approved.
- **Releases a held admin scheduled still go live**, attributed to that
  admin. Who started a release is a record of who did it, not permission to
  publish.
- **Restored schedules fire as restored.** Content scheduled to publish,
  unpublish or archive, and releases scheduled to go live, whose time has
  passed go ahead within a minute of the app starting. Nothing holds them
  back after a restore. Backup schedules work the same way
  ([Restoring the database brings back the schedules](#restoring-the-database-brings-back-the-schedules)).
- **An automation rule that sends mail to a typed address still sends it**
  (`send_email` with a literal `to`). The address is not tied to an account,
  so there is no hold to check.

### Webhook URLs in backups and after a restore

A webhook endpoint's URL is stored encrypted (#2794), under a key derived from
`SECRET_KEY_BASE`. Releases up to v1.19.1 stored it in plaintext.

**These backups hold the URLs in full**, and for Slack, Teams, Discord or Zapier
the URL is enough to post to the channel:

- every backup taken before the upgrade, in the endpoints and in the delivery
  log. That includes the one
  [the upgrade's own boot takes](#what-a-boot-does-before-it-migrates) before it
  migrates;
- one taken after the upgrade but before the old plaintext copy is cleared,
  about ten minutes after the first boot, or when you run
  `KilnCMS.Webhooks.UrlBackfill.run()` yourself if you turned the boot job off;
- one taken after `KilnCMS.Webhooks.UrlBackfill.revert()`, which writes the
  plaintext back for a rollback.

Nothing rewrites a backup already taken. If one may have been read, regenerate
the URL at the provider and
[save it on the endpoint](webhooks.md#see-or-change-an-endpoint-url). Otherwise
they go as your retention deletes them; remember the off-site copies and any
backup you keep as a recovery point.

**After a restore:**

- **Of an older backup, into this release:** nothing to do. The boot migrates
  it, which encrypts the URLs and masks the delivery log, and clears the
  plaintext about ten minutes later.
- **With another `SECRET_KEY_BASE`:** each row at `/editor/webhooks` says "URL
  unreadable". Restart with the key the backup was made under, or
  [enter the URLs again](webhooks.md#mend-an-endpoint-whose-url-is-unreadable).
- **Of a backup made on this release, into v1.19.1 or earlier:** that release
  finds no URL, and 10 failed deliveries in a row switch an endpoint off. Start this release on the
  restored database first, run `revert()`, and then switch
  ([Rolling back past encrypted webhook URLs](releasing.md#rolling-back-past-encrypted-webhook-urls)).

### Exit codes and the status line

Success is **exit 0 and, as the last line on stdout, exactly one of these**:

| Status line | Meaning |
|---|---|
| `KILN_RESTORE_ACCESS_STATUS=ended-held-and-checked` | Old access ended, every staff account but the kept admin held, and both checked |
| `KILN_RESTORE_ACCESS_STATUS=ended-and-checked-accounts-kept` | Old access ended and checked, with `RESTORE_KEEP_ACCOUNTS=1`: no account was held |

The line is printed only after the check has passed, and never in a warning
or a prompt, so automation can require both. A log that lacks the line is a
run that did not succeed, whatever else it says.

The earlier value, `ended-and-checked`, is retired and never printed, so
automation that compares the whole line fails until it is updated rather
than passing a restore it no longer describes. Compare the exact line, not
a prefix: `ended-and-checked-accounts-kept` starts with the old value, and a
prefix match would take a restore that held nobody for one that did. If
your automation runs restores that should hold accounts, accept only
`ended-held-and-checked`.

| Exit | Meaning | What to do |
|---|---|---|
| 0 | Restored; old access ended and checked, and the staff accounts held unless `RESTORE_KEEP_ACCOUNTS=1` | Carry on with the runbook |
| 1 | Refused, or interrupted by a signal, before anything changed: nothing was restored or ended (a bad dump or sidecar, a URL the script can't read, `RESTORE_KEEP_ADMIN` missing or malformed, a `psql` older than 15, a connection that failed or reached another database, a confirmation that didn't match, Ctrl-C at the prompt) | Fix what the message says and run it again |
| 2 | Old access ended and checked, but `pg_restore` reported errors (for `drill`, or a sanity check failed): data may be missing | Don't serve it. Restore again into a new, empty database; to see the errors, see below |
| 3 | **Old access may still work, or accounts may not be held**: the cleanup, the hold, or their check failed or did not run | Don't serve it. Keep every Kiln server stopped, make sure no `pg_restore` is still running, then run `end-access` with `RESTORE_KEEP_ADMIN`. If the message says the account tables are not in a shape the script can hold, `end-access` would refuse the same way: run it with `RESTORE_KEEP_ACCOUNTS=1` and review every account by hand |
| 4 | Old access ended and checked, but the status line could not be written (stdout was closed or its reader went away) | Run `end-access` to confirm, or run the restore again with its output kept |
| 5 | Old access ended and checked, but `RESTORE_KEEP_ADMIN` names no usable admin in the restored database, so **no account was held**: the backup's passwords and passkeys still work. The message says why: no account has that address, the account is not an admin by its own role (or is erased, or was already held in the backup), or more than one account matches | Don't serve it. Run `end-access` with `RESTORE_KEEP_ADMIN` naming an admin who is in this database, or restore again. Nothing was held, so a typo never locks out the admin you meant |
| 128+N | Interrupted by signal N (130 for Ctrl-C, 143 for `kill`, 129 for a hangup) after the load (for `end-access`, the cleanup) had started, and the cleanup, the hold and the check still ran and passed. For `db` and `drill` the restore is incomplete | Don't serve it: restore again into a new database. After `end-access`, the access is ended, and the accounts held unless `RESTORE_KEEP_ACCOUNTS=1` |

When more than one applies, the exit is the first of 3, 5, 128+N and 2: a
run that may have left access working always says so, and one that held
nobody says so before it reports a signal or a load error.

After `kill -9`, or a lost host, there is no final message at all: the
banner the script printed before the load is the last word. Treat the
database as unsafe, check that no `pg_restore` is still running against it,
and either drop it or run `end-access`. A signal that stops the cleanup
itself (a second Ctrl-C reaches `psql` too) gives exit 3, never 128+N. A connection lost while a table's cleanup commits leaves it unknown
whether it committed: the check, or `end-access`, settles it.

Status messages are best effort: a closed terminal or a broken pipe never
stops the cleanup or the check. The error output of `pg_restore` and `psql`
is not shown, only how many lines it had, because a server's error can
quote a row of the dump. To see why a load failed, run `pg_restore` yourself
against a scratch database no Kiln server uses, and treat its output as
holding backup data. Keep the script's output anyway, for example
`./scripts/restore.sh db … 2>&1 | tee restore.log`, and run long restores
under `tmux` or `nohup`.

### End the access in a database restored another way

`restore.sh end-access` ends and checks the stored access in
`RESTORE_DATABASE_URL` and holds its staff accounts, without restoring
anything: the same cleanup, hold and check as `db`, with the same
`RESTORE_KEEP_ADMIN` (or `RESTORE_KEEP_ACCOUNTS=1`). Use it for:

- a database restored another way: a provider or volume snapshot, a
  point-in-time recovery, a plain `pg_restore`, or an older copy of
  `restore.sh`. Give the copy an endpoint no Kiln server uses, run
  `end-access`, then switch;
- a `restore.sh db` that exited 3 or 5, or was killed;
- rows of the five access tables ([which](#what-a-database-restore-ends-and-what-it-does-not)) copied into a live database by hand.

```bash
RESTORE_DATABASE_URL=postgres://…/kiln_prod \
RESTORE_KEEP_ADMIN=you@example.com \
  ./scripts/restore.sh end-access
```

It looks the kept admin up before it asks for anything. If
`RESTORE_KEEP_ADMIN` names no usable admin in that database, or the
account tables are in a shape it can't hold, it stops with exit 1 and
"nothing was ended".

It ends **all** current access in that database, including any issued since
it was restored, so run it with every Kiln server stopped. It asks you to
type `END ALL ACCESS IN <database>`, with the database name the server
reports; `RESTORE_CONFIRM=yes` is not accepted, and for a script you can pipe
the phrase in on stdin. It refuses while a `pg_restore` is connected to the
database, but it can't see every one, so check your own processes too. With
nothing live and every staff account already held, it changes nothing and
still checks. Its status line means the access ended and the accounts were
held, not that the data is complete. It is never run automatically, at
boot or during an upgrade.

**Running it again holds every staff account again**, including the ones
you approved since the restore: each approval set a new password, which is
no longer the hold, so the account is staff and unheld once more. Approve
them again afterwards. Accounts still held keep their original hold time.

### Approve the held accounts before reopening

<a id="review-the-restored-accounts-before-reopening"></a>

After `restore.sh db` (or `end-access`) exits 0 with
`KILN_RESTORE_ACCESS_STATUS=ended-held-and-checked`, only the admin you
named in `RESTORE_KEEP_ADMIN` can sign in among the staff, with the
password or passkey and authenticator app the backup had. Everyone else
with an admin or editor role, or a read audience no membership tier
claims, is held. With the site
still closed:

1. **Start the app on this release or a later one**, never an older one
   ([why](releasing.md#rolling-back-after-a-database-restore)), and sign in
   as the kept admin. The jobs and schedules the backup had start running
   now: held accounts are sent nothing meanwhile, but overdue scheduled
   content and releases go live within a minute
   ([Background work restored with the database](#background-work-restored-with-the-database)).
2. **Open Accounts** (`/editor/accounts`). A notice counts the held
   accounts; **Review them**, or **Status** → **Held after a restore**,
   lists them.
3. **For each held account, decide whether it should have its access
   back.** Check its role, sites, temporary roles and audiences against
   what you know changed since the backup. Demote it, remove it from a
   site, or delete it first if it should have less; the hold stays on
   through all of these.
4. **Approve the ones you trust** with **Approve and email a password
   link**. The person gets a link to set a new password; their
   authenticator app still works, and they add their passkeys again. The
   steps, and what to do when the email doesn't go out, are in
   [Approve accounts held after a restore](account-administration.md#approve-accounts-held-after-a-restore).
   Leave held anyone removed, suspended or erased since the backup, and
   repeat any erasure from its own records.
5. **Single sign-on:** providers, client secrets, verified domains and
   identity links. A held account's identity links are kept, and work again
   once it is approved.
6. **API keys and invitations:** all of them are now revoked or expired.
   Issue new keys only after checking their owner and scope, and resend only
   the invitations still wanted. The updater's credentials are revoked and
   any open upgrade request is expired too: the updater needs a new
   credential before it can be used again.
7. **Plugins and overlays:** their own users, tokens, keys and jobs. The
   hold covers Kiln's own sign-in only.
8. **The key that signs published content,** if Kiln generated your RSA
   key. When the backup is from 1.18.1 or earlier, or from before you
   accepted the key, Kiln refuses it: new content is `unsigned`, and what
   the key signed doesn't verify. Compare the key's id with a copy you kept
   outside the database, then accept it
   ([the steps](provenance.md#if-kiln-refuses-the-stored-rsa-key)). If you
   mount your RSA key, that one signs as before.

Then start every node on the release you mean to serve, check that a new
session, API key and invitation work, take a new backup, and reopen.

**If any node ran v1.13.x or earlier within the last 24 hours, mind its
collaborative-editing tokens.** Those releases signed tokens that aren't
tied to a session, and this release still accepts one for up to 24 hours
after it was made. Ending the stored access doesn't stop them, and neither
does a new `TOKEN_SIGNING_SECRET`: they are signed with `SECRET_KEY_BASE`,
which a restore keeps. A held account's token is refused, so after a restore
that held the accounts only the kept admin's would still work. After a
restore with `RESTORE_KEEP_ACCOUNTS=1`, every editor's would. If the restore
is because of a break-in, or follows taking someone's access away, keep the
site closed until 24 hours after the last node of v1.13.x or earlier
stopped. A routine restore, or one where every node already ran v1.14.0 or
later, needs no wait
([Rolling back after a database restore](releasing.md#rolling-back-after-a-database-restore)).

The kept admin's own account came back from the backup too: if it may have
been compromised since, change its password and review its passkeys and
authenticator app first.

### Restore without holding accounts

`RESTORE_KEEP_ACCOUNTS=1` in place of `RESTORE_KEEP_ADMIN` restores, ends
the stored access and checks it, but holds no account:

```bash
RESTORE_DATABASE_URL=postgres://…/kiln_prod_restored \
RESTORE_KEEP_ACCOUNTS=1 \
  ./scripts/restore.sh db kiln-db-<stamp>.dump
```

Use it only for a **routine** restore: no break-in, and no access taken
away since the backup was made. Rolling back a failed upgrade is the usual
case, and the one that needs it, because a database with holds must not be
served by a release older than the hold
([Rolling back after a database restore](releasing.md#rolling-back-after-a-database-restore)).

The script prints this banner on both stdout and stderr before the
confirmation prompt (in `drill`, before the load) and again at the end:

```text
################################################################
# ACCOUNTS NOT HELD (RESTORE_KEEP_ACCOUNTS=1): passwords, passkeys,
# roles and memberships from the backup work as they did. Use this
# only for a routine restore: no break-in and no access removed
# since the backup.
################################################################
```

Success is `KILN_RESTORE_ACCESS_STATUS=ended-and-checked-accounts-kept`.
Everyone who could sign in when the backup was taken can sign in again, so
review the accounts by hand before reopening: every admin and editor's
password and passkeys (including ones removed since the backup), their
authenticator app, recovery codes, role, memberships, custom roles,
audiences and temporary grants, and anyone removed, suspended or erased
since the backup. `/setup` opens whenever no user has the `admin` role, so
if no trustworthy admin is in the restored database, don't start or expose
the site.

`RESTORE_KEEP_ACCOUNTS` accepts only `1`, and not together with
`RESTORE_KEEP_ADMIN`. It works the same way for `drill` and `end-access`.

### What can go wrong when restoring a dump

`restore.sh db` and `restore.sh drill` check the dump against its sidecar
`kiln-db-<stamp>.sha256` before they ask for confirmation, create the
database or run `pg_restore` (#2877). The sidecar must hold one well-formed
line, name exactly the dump and nothing else, and match its bytes
(`sha256sum -c`, or `shasum -a 256 -c` on macOS). It is the same check
`restore.sh media` makes, and the reason it reads the sidecar and never
`manifest.json` is in
[ADR 0035](decisions/0035-the-per-stamp-sidecar-not-the-manifest-is-the-only-restore-time-checksum-authority.md).

| Message (abridged) | Meaning |
|---|---|
| `checksum verification FAILED for kiln-db-<stamp>.dump — nothing was restored` | The dump is not the file the backup wrote: damaged in transit, truncated, or altered. Fetch it again, or use another copy or an older stamp. |
| `kiln-db-<stamp>.sha256 does not list exactly kiln-db-<stamp>.dump — nothing was restored` | The sidecar names another file, or more than one. Fetch the sidecar that belongs to this dump. |
| `kiln-db-<stamp>.sha256 has a missing or malformed checksum line — nothing was restored` | The sidecar is empty, truncated or edited. |
| `WARNING: no checksum found for this database dump.` (a banner) | No sidecar next to the dump, or the dump is not named `kiln-db-<stamp>.dump`, so there is no stamp to find one by. The restore continues unverified. Fetch the sidecar, or rename the dump back, to have it checked. |
| `RESTORE_REQUIRE_CHECKSUM=1 and no checksum was found — nothing was restored` | As above, with `RESTORE_REQUIRE_CHECKSUM=1` set, which now covers `db` and `drill` as well as `media`. |
| `neither sha256sum nor shasum is installed — cannot verify kiln-db-<stamp>.sha256` | Install coreutils (or use macOS's `shasum`); nothing was restored. |
| `pg_restore cannot read kiln-db-<stamp>.dump — nothing was restored or ended` | The dump is not an archive `pg_restore` can list: damaged, or from a newer client than the one on `PATH`. |
| `could not connect to … with --no-password … — nothing was restored or ended` | The server refused the connection, or wanted a password the URL, `PGPASSWORD` or `~/.pgpass` didn't supply. |
| `RESTORE_DATABASE_URL names '…' but the server connected to another database — nothing was restored or ended` | The URL's database and the one the server reports differ, for example through a query parameter or a pooler. Use a direct URL that names the database once. |
| `cannot tell which database RESTORE_DATABASE_URL names` | A `key=value` string without one plain `dbname=`, or a URL without a database. |
| `pg_restore reported errors (exit N)` (exit 2) | The access was ended and checked, but data may be missing. See [Exit codes](#exit-codes-and-the-status-line). |
| `OLD ACCESS MAY STILL WORK. DO NOT SERVE THIS DATABASE.` (exit 3) | The cleanup, the hold or the check failed: a table locked for over a minute, a trigger or a row-level security policy that refused the update, a lost connection. The message above it names the table. Fix it, then run `end-access`. |
| `RESTORE_KEEP_ADMIN is required: the email of an admin in the restored database, … — nothing was restored or ended` | `db` and `end-access` need one of `RESTORE_KEEP_ADMIN` or `RESTORE_KEEP_ACCOUNTS=1`. Name an admin you trust who is in the backup (step 3 of the runbook above). |
| `RESTORE_KEEP_ADMIN is not an address this script accepts: … — nothing was restored or ended` | The value must be printable ASCII, at most 254 bytes, with exactly one `@` and no space, quote or backslash. The script never prints the address it was given. |
| `RESTORE_KEEP_ADMIN and RESTORE_KEEP_ACCOUNTS=1 contradict each other: set one of them` | Unset one. |
| `RESTORE_KEEP_ACCOUNTS accepts only 1` | Any other value, `yes` or `true` included, is refused. |
| `psql 14 is too old: RESTORE_KEEP_ADMIN needs psql 15 or later (for \getenv)` | The script hands the address to `psql` through its environment, read with `\getenv`, which `psql` 15 added; this keeps the address out of every command line and out of the SQL text. Install a newer client (the server can be older), or use `RESTORE_KEEP_ACCOUNTS=1` for a routine restore. Nothing was changed. |
| `RESTORE_KEEP_ADMIN names no usable standing admin in <database>: no account has that address` (exit 5 from `db` and `drill`; exit 1 and "nothing was ended" from `end-access`) | No account in the restored database has that email. Check the address, and that it was in the backup. |
| `…: the account with that address is not a standing admin, is erased, or was already held in the backup` | The account's own role isn't admin (a temporary admin grant or a site admin role doesn't count), it was erased, or the backup was taken while it was held. Name another admin. |
| `…: more than one account matches that address` | More than one admin account has that email, differing only in case. Name another admin. |
| `NO ACCOUNT WAS HELD. DO NOT SERVE THIS DATABASE.` (exit 5) | The banner after one of the three messages above. The stored access was ended and checked; run `end-access` with an admin who is in the database. |
| `public.users is missing: this does not look like a Kiln database` (exit 3) | The target has no `users` table to hold. |
| `<table>.<column> is missing or not of the type this script expects`, or `… is not of the type this script expects` (exit 3) | An account table has a column the hold needs missing, or one it reads in an unexpected type, for example after a hand-made schema change. No account was held. `end-access` refuses the same way, so run it with `RESTORE_KEEP_ACCOUNTS=1` and review the accounts by hand. |
| `public.passkeys is missing, but schema_migrations records the migration that created it` (exit 3) | The database once had passkeys and the table is gone, so their rows may be somewhere the script can't delete them. Restore again from an intact dump. |
| `the address in RESTORE_KEEP_ADMIN did not reach the server intact (psql's \getenv found no value)` (exit 3) | The `psql` used did not pass the address on, so nothing was held (from `end-access`: exit 1, nothing was ended). Check which `psql` is first on `PATH`. |

To check a dump by hand, from the directory that holds both files:
`sha256sum --strict -c kiln-db-<stamp>.sha256` (`shasum -a 256 --strict -c`
on macOS).

The messages only an encrypted dump (`.dump.age`) can give, about the key
and `age`, are under
[Restoring an encrypted backup](#restoring-an-encrypted-backup).

### Restore a media set that has several parts

Starting point: all parts of one stamp and their sidecar are in a single
directory (for example `rclone copy r2:kiln-backups/media/ . --include
"kiln-media-20260805-031700*"`).

1. Run `restore.sh media` with whichever form is handy; all four mean the same
   set:

   ```bash
   export RESTORE_MEDIA_DIR=/data/kiln/uploads
   ./scripts/restore.sh media ./kiln-media-20260805-031700.part01.tar.gz  # any one part
   ./scripts/restore.sh media ./kiln-media-20260805-031700.part*.tar.gz   # explicit paths
   ./scripts/restore.sh media ./kiln-media-20260805-031700                # stamp prefix
   ./scripts/restore.sh media ./kiln-media-20260805-031700.tar.gz         # legacy single archive
   ```

2. Expect, in order: `==> Verifying checksums from kiln-media-<stamp>.sha256`
   and an `OK` line per part; then `==> [1/2] Extracting …part01.tar.gz →
   /data/kiln/uploads`, `[2/2] …`, and `done.`

A restored database without its media refuses uploads if its volumes were marked:
[Volume markers](media-pipeline.md#volume-markers) says what to run when the
files are gone for good.

What the script checks **before it extracts anything** (a failure stops with
"nothing was extracted"):

- the parts share one stamp, are numbered 01..N with no gap or duplicate
  (sorted by number, not by name), and are not mixed with a legacy single archive;
- the sidecar lists exactly the parts present, every line is a well-formed
  hash, and the hashes match (`sha256sum -c`, or `shasum -a 256 -c` on macOS);
- every part lists cleanly with `tar -tzf`, and no member has an absolute path
  or a `..` component, nor is a symlink or hardlink whose target is absolute or
  contains `..`. That last rule also refuses a harmless `d/x -> ../y` link:
  extract such a set by hand once you have looked at it. The reasoning is in [ADR 0036](decisions/0036-restore-refuses-absolute-and-dot-dot-members-and-links-even-harmless-ones.md).

It also refuses a set with a `kiln-media-<stamp>.*.partial` file beside it,
cron's (`kiln-media-<stamp>.sha256.partial`) or an in-app step's
(`kiln-media-<stamp>.part02.tar.gz.48211-2.partial`): a backup is still
writing that stamp, or was killed while writing it.

Missing sidecar on a legacy single archive: the script prints a loud warning
and continues, because backups from before checksums have none. Set
`RESTORE_REQUIRE_CHECKSUM=1` to abort instead. Missing sidecar on a `.partNN`
set: the script warns and stops, because every complete part set has a sidecar,
so one without is most likely what a killed run left behind and would restore
with files missing. If you know the set is whole (you removed the sidecar
yourself, say), set `RESTORE_ALLOW_PARTS_WITHOUT_CHECKSUM=1` to restore it
anyway. It never falls back to the hashes in `manifest.json`; the sidecar is the
supported record. The reasoning is in [ADR 0035](decisions/0035-the-per-stamp-sidecar-not-the-manifest-is-the-only-restore-time-checksum-authority.md).

**By hand** (no script): check the sidecar, and extract only if it passed.

```bash
cd /backups/media &&
  sha256sum --strict -c kiln-media-20260805-031700.sha256 &&
  for p in kiln-media-20260805-031700.part*.tar.gz; do
    tar -xzf "$p" -C /data/kiln/uploads
  done
```

On macOS, use `shasum -a 256 --strict -c` in place of `sha256sum --strict -c`.
The `&&` is the point: without it a failed check still extracts, and `--strict`
fails on a sidecar line it cannot parse instead of skipping it. Unlike
`restore.sh`, the check only covers the parts the sidecar lists: a stray
`.partNN` file that it doesn't list passes the check and the glob extracts it
anyway, so first make sure the directory holds only the parts the sidecar
names (`restore.sh` refuses such a set). The order
of the parts does not matter, past `part99` too: each file is in exactly one
part, and directories are not archived, so no part overwrites another. Plain
`tar -xzf` per part is the supported manual form. `cat parts | tar -xzi` works
only with GNU tar and is not supported.

What can go wrong:

| Message (abridged) | Meaning |
|---|---|
| `missing part03 in the set for <stamp>` | A part was not copied back. Fetch it; nothing was extracted. |
| `duplicate part02 …` | The same number given twice. |
| `refusing to mix stamps` / `mix a single archive with parts` | Arguments from two backups. Pass one set. |
| `<sidecar> lists <file>, which is missing from the set` | The last part is missing, which contiguity alone cannot see. |
| `checksum verification FAILED` | A part is damaged or was altered. Re-fetch it, or use another copy. |
| `… has a missing or malformed checksum line` | The sidecar is truncated or edited. |
| `contains an absolute or '..' path, or a link pointing outside the tree` | Refused for safety, see above. |
| `RESTORE_REQUIRE_CHECKSUM=1 and no checksum was found` | No sidecar next to the archive or parts, and you asked for one. |
| `the part set for <stamp> has no sidecar, so it is probably incomplete` | Parts with no `kiln-media-<stamp>.sha256`. Fetch the sidecar if it exists; otherwise the set is probably from a killed run. `RESTORE_ALLOW_PARTS_WITHOUT_CHECKSUM=1` restores it anyway. |
| `kiln-media-<stamp>.sha256.partial is beside the set for <stamp>` | A backup is writing this stamp, or was killed while writing it. Wait for a running backup to finish, or pick another stamp. A leftover from a killed run is [removed](#when-a-cron-run-is-killed-outright-2478) by `backup.sh prune` once every file of the stamp is 12 hours old, or sooner by an in-app backup once History has recorded the run; the set is then refused for its missing sidecar, unless it was a single finished archive. |

## Restore drill (quarterly)

An untested backup is a hope, not a backup. Once a quarter:

```bash
RESTORE_DATABASE_URL=postgres://localhost/kiln_drill_scratch \
  ./scripts/restore.sh drill /var/backups/kiln/db/<newest>.dump
```

Run it on the dump where its `kiln-db-<stamp>.sha256` sidecar sits beside it,
as in `BACKUP_DIR/db/`: the drill checks the dump against it first (#2877),
exactly as `restore.sh db` does
([what can go wrong](#what-can-go-wrong-when-restoring-a-dump)), so a drill
also proves the sidecar matches. The drill restores into a throwaway DB (the
name must look throwaway — it refuses otherwise, before the checksum check),
ends and checks its stored access exactly as `restore.sh db` does, and then
sanity-checks core tables (`users`, `pages`, `posts`,
`media_items`, `schema_migrations`). The sessions, sign-in links, API keys
and invitations in the drill database are therefore ended on purpose, as in
a real restore.

To drill an encrypted dump, set `RESTORE_IDENTITY_FILE` to the key file and
give the drill the `.dump.age` file
([Restoring an encrypted backup](#restoring-an-encrypted-backup)). Drilling
with the offline key is how you find out, before you need it, that the key
you kept still opens your backups.

A drill also holds the staff accounts, as a real restore does, so a dump
whose account tables the hold can't handle fails in the drill rather than in
an emergency. `RESTORE_KEEP_ADMIN` is optional here: without it every staff
account is held, admins included (roles are untouched, so `/setup` stays
closed). Set it to the admin you would name in a real restore to rehearse
that too: an address that names no usable admin gives exit 5, as `db`
would. `RESTORE_KEEP_ACCOUNTS=1` holds nobody, as in `db`.

A drill succeeds with exit 0 and the same
`KILN_RESTORE_ACCESS_STATUS=ended-held-and-checked` last line
(`…=ended-and-checked-accounts-kept` with `RESTORE_KEEP_ACCOUNTS=1`); the
[exit codes](#exit-codes-and-the-status-line) are the same, with a failed
sanity check as exit 2. A drill tests the real restore, not whether an
archive can be restored unchanged. To go further and boot a real instance
against the drill DB, **scrub it first** — it contains production PII and
webhook config: `STAGING_DATABASE_URL=… ./scripts/staging.sh scrub` (for a
dump from an earlier release,
[migrate it first](staging-environments.md#migrate-an-older-clone-before-you-scrub-it); the
staging tooling exists precisely for "serve a prod clone safely" —
[staging-environments.md](staging-environments.md)). Then drop it with
`STAGING_DATABASE_URL=… ./scripts/staging.sh down`, which drops it on the
server the URL names.

The two scripts check the name against different lists, both in any case.
The drill takes a name containing `drill`, `staging`, `scratch` or `tmp`; the scrub and
`staging.sh up` and `down` take one containing `staging`, `preview`,
`ephemeral`, `tmp` or `scratch`, in any case. A name like
`kiln_drill_scratch` passes both. A plain `kiln_drill` passes the drill but
is refused by the scrub and `down` unless you set `KILN_STAGING_FORCE=true`.
The drill's closing hint drops the database on the server
`RESTORE_DATABASE_URL` names:
`dropdb --maintenance-db='<the URL without its password>&dbname=postgres' -- '<name>'`,
with the password exported as `PGPASSWORD`. Releases up to 1.14 printed a bare
`dropdb <name>`, which connects to libpq's default server
([#3329](https://github.com/The-Verscienta/kiln_cms/issues/3329)).

`bin/backup preflight <stamp>` checks a backup in `BACKUP_DIR` before a
drill or a restore
([Check a backup before a restore](backup-cli.md#check-a-backup-before-a-restore)).
It restores nothing, so it doesn't replace the drill.

Record each drill here:

| Date | Backup file | Restored by | Outcome |
|---|---|---|---|
| _(add rows as drills happen)_ | | | |

## Environment reference

The rows marked **backup + app** are read by both paths, `scripts/backup.sh`
and the app (`config/runtime/prod/backups.exs` → `KilnCMS.Backups`), by the same
names, so a deployment configured for cron needs nothing extra for the console.
The app reads them in production only.

| Variable | Script | Meaning |
|---|---|---|
| `DATABASE_URL` | backup | source DB (read-only): `postgres://`, `postgresql://` or `ecto://`; the password reaches `pg_dump` as `PGPASSWORD` only, and a `key=value` string with a password, or a URL with `sslpassword`, is refused ([connection URLs](#which-database-url-the-backup-tools-accept-2719)). The app's `DATABASE_SSL` doesn't reach the script: put `sslmode=` in this URL to require TLS ([TLS](#how-the-backup-tools-choose-tls-2830)) |
| `BACKUP_DIR` | backup + app | local backup root (default `/var/backups/kiln`) |
| `MEDIA_DIR` | backup + app | uploads root (Local adapter only; omit on S3). Defaults to `KILN_MEDIA_ROOT` when that is set and `S3_BUCKET` is not |
| `BACKUP_KEEP_DAYS` | backup + app | local retention, 1 to 2147483647 days (default 14; anything else keeps 14 and warns): the age at which a backup may be deleted ([keep rules](#what-retention-deletes-and-what-it-keeps)); an in-app schedule may keep its own backups longer or shorter ([per schedule](#set-how-long-a-schedule-keeps-its-backups)) |
| `BACKUP_ENABLED` | app | set false to disable the in-app path only; cron is unaffected (default true) |
| `KILN_BACKUP_MARKER_SYNC_CRON` | app | when the app moves the [last-good](#the-last-good-marker) and [hold](#the-hold-markers) markers for cron's backups (default `*/15 * * * *`; `false` turns it off). Read in every environment, and not turned off by `BACKUP_ENABLED=false` |
| `BACKUP_STALE_AFTER_HOURS` | app | how old before the console warns (default 36); an in-app schedule replaces it for the components it covers ([threshold rules](#how-a-schedule-sets-the-alarm-threshold)) |
| `KILN_BACKUP_SCHEDULER_CRON` | app | when the app checks its [in-app schedules](#schedule-backups-in-the-app) (default `* * * * *`; `false` turns every schedule off, and so does a value that isn't a cron expression or names no real date, such as `0 0 31 2 *`; the Schedule tab says which). Read in every environment, and not turned off by `BACKUP_ENABLED=false` |
| `KILN_BACKUP_HOLD_SWEEP_CRON` | app | when the app moves along the [backups held before an editor operation](#when-a-hold-keeps-a-backup) (default `*/5 * * * *`; `false` turns it off, and with it the reopening of a form whose delete job was killed before it deleted). Read in every environment, and not turned off by `BACKUP_ENABLED=false` |
| `BACKUP_MEDIA_PART_MB` | backup + app | target ceiling on one media part's input size, 16 to 10240 (default 400) |
| `BACKUP_MEDIA_EXCLUDE` | backup + app | comma-separated globs the media archive leaves out (default none) |
| `BACKUP_FREE_SPACE_CHECK` | backup + app | `false` (also `0`, `no`, `off`) skips the free-space check made before the dump and before the media parts (default on; anything else keeps it on, with a warning: at boot in the app, on stderr from `backup.sh`). For media that compresses well, or a `df` that misreports the disk ([Disk space](#media-backups-in-parts-2218)) |
| `BACKUP_LOCK_WAIT_SECONDS` | backup + app | how long `pg_dump` waits for each table lock before it gives up, 1 to 3600 (default 600; anything else keeps 600 and warns). Also the demo golden capture's ([lock waits](#when-pg_dump-waits-for-a-table-lock-2844)) |
| `TMPDIR` | backup | where `backup.sh` builds the media file lists and keeps the record of its running child that the [heartbeat](#when-a-cron-run-is-killed-outright-2478) reads (default `/tmp`); removed when it exits |
| `BACKUP_TRIGGER` | backup | label recorded in the manifest (default `cron`) |
| `BACKUP_RCLONE_REMOTE` | backup + app | off-site rclone remote (strongly recommended). Each file is re-hashed before its copy; a refused copy fails the run, and so does a failed one, unless an in-app backup reached another [destination](#send-backups-to-several-destinations) (then it is partly off-site). The official image ships `rclone`; set without it, an in-app run fails ([above](#it-needs-the-client-tools-in-the-image)) |
| `BACKUP_LOCAL_DESTINATION_ROOTS` | app | comma-separated absolute directories a **Directory on this server** destination may be under (default unset: that kind isn't offered). One relative or `..` entry drops the whole list with a boot warning ([details](#let-backups-be-written-to-a-directory-on-this-server)). Read in production and development |
| `BACKUP_RCLONE_REMOTE_PRUNE` | app | `true` lets in-app backups prune `BACKUP_RCLONE_REMOTE`, deleting only what this backup directory's in-app backups sent there (default `false`; `scripts/backup.sh` never prunes the remote) ([details](#pruning-backup_rclone_remote)) |
| `BACKUP_S3_PRIVATE_HOSTS` | app | comma-separated exact host names or IP addresses an **S3-compatible storage** destination may reach on a private or loopback address, or over `http://` (default unset) ([details](#reach-a-store-on-your-own-network)). Read in every environment |
| `BACKUP_SFTP_PRIVATE_HOSTS` | app | the same for an **SFTP server** destination, its own list: a host in `BACKUP_S3_PRIVATE_HOSTS` or `BACKUP_WEBDAV_PRIVATE_HOSTS` is not open to SFTP (default unset) ([details](#reach-an-sftp-server-on-your-own-network)). Read in every environment |
| `BACKUP_WEBDAV_PRIVATE_HOSTS` | app | the same for a **WebDAV server** destination, its own list, and it never allows `http://` (default unset) ([details](#reach-a-webdav-server-on-your-own-network)). Read in every environment |
| `BACKUP_PING_URL` | backup | dead-man's-switch ping, requested by `scripts/backup.sh` after a successful run. Cron's alone: the app never requests it, and an in-app schedule pings a URL of its own ([ping URL](#ping-an-outside-check-after-each-scheduled-backup)) |
| `BACKUP_DATABASE_URL` | app | connection string the in-app backup dumps, for a connection the app cannot derive from `DATABASE_URL` or the Repo config (a unix-socket repo). Unset, it uses `DATABASE_URL` when that names the connected database, else a URL rebuilt from the Repo. Any of them may be `ecto://`; `ssl=false` becomes `sslmode=disable` and Ecto's pool options are dropped ([connection URLs](#which-database-url-the-backup-tools-accept-2719)). The tools' TLS follows the app's unless this URL sets `sslmode` ([TLS](#how-the-backup-tools-choose-tls-2830)). The [pre-migrate backup](#which-database-the-pre-migrate-backup-dumps) dumps through it only after checking, with `psql`, that it reaches the database being migrated |
| `BACKUP_BEFORE_MIGRATE` | app | `false` takes no database backup before the release migrations at boot (default true) ([details](#backups-before-risky-operations-2228)) |
| `BACKUP_BEFORE_MIGRATE_REUSE_MINUTES` | app | a verified dump that finished at most this many minutes ago is reused instead of a new pre-migrate dump, 0 to 1440 (default 10; 0 never reuses) ([details](#take-the-backup-yourself-right-before-a-deploy)) |
| `BACKUP_BEFORE_MIGRATE_TIMEOUT_MINUTES` | app | how long the pre-migrate dump, its check and its encryption may take, and how long a boot waits for another server's, 1 to 1440 (default 60) |
| `BACKUP_BEFORE_ALLOW_FAILURE` | app | comma-separated operations whose failed backup does not stop them: `migrate`, `empty_trash`, `delete_form` or `all` (default unset: a failed backup blocks). One unknown name refuses the whole value ([details](#skipped-failed-or-let-through)) |
| `BACKUP_BEFORE_EMPTY_TRASH` | app | `false` (also `0`, `no`, `off`) lets **Empty trash** delete at once, with no backup first (default true) ([details](#backups-before-an-editor-operation)) |
| `BACKUP_BEFORE_EMPTY_TRASH_REUSE_MINUTES` | app | a verified in-app backup this recent is held for Empty trash instead of a new one, 0 to 1440 (default 10) |
| `BACKUP_BEFORE_DELETE_FORM` | app | as `BACKUP_BEFORE_EMPTY_TRASH`, for deleting a form that has submissions (default true) |
| `BACKUP_BEFORE_DELETE_FORM_REUSE_MINUTES` | app | as `BACKUP_BEFORE_EMPTY_TRASH_REUSE_MINUTES`, for deleting a form (default 10) |
| `BACKUP_ENCRYPTION_KEY`, `BACKUP_ENCRYPTION_KEY_FILE` | backup + restore + app | an age post-quantum identity (`AGE-SECRET-KEY-PQ-1…`), or a file holding one: key mode. Every new backup, in the app and from `scripts/backup.sh db`, `media` and `all`, is encrypted to its recipient (and to `BACKUP_ENCRYPTION_RECIPIENT`'s); `backup.sh` then needs `age` 1.3 or later on the host. A value the app can't use stops the boot (default unset) ([details](#encrypting-backups)). `scripts/backup.sh verify` decrypts and lists the newest `.age` files with it, and `scripts/restore.sh` decrypts with it when `RESTORE_IDENTITY_FILE` is unset; both refuse when the two are set together ([details](#encrypted-backup-files)) |
| `BACKUP_ENCRYPTION_RECIPIENT`, `BACKUP_ENCRYPTION_RECIPIENT_FILE` | backup + app | one or more age post-quantum recipients (`age1pq1…`), or a file holding them: recipient mode, alone or beside a key. Every new backup, in the app and from `scripts/backup.sh db`, `media` and `all`, is encrypted to each; at most 16 keys in all, the key's own included. Same boot refusals, and `backup.sh` refuses the same values before it dumps (default unset) ([details](#encrypting-backups)) |
| `RCLONE_CONFIG`, `RCLONE_CONFIG_<NAME>_*`, `RCLONE_RETRIES` | rclone | read by `rclone` itself, which inherits the environment of whichever path runs it: the named remote's configuration file or settings, and rclone's retry count (default 3). Kiln does not read them. `kiln_offsite` is reserved ([above](#off-site-credentials-stay-out-of-the-rclone-command-line-2690)) |
| `RESTORE_DATABASE_URL` | restore | target DB for `db`/`drill`/`end-access`: `postgres://`, `postgresql://` or `ecto://`; the password reaches `pg_restore`/`psql` as `PGPASSWORD` only, and a `key=value` string with a password, or a URL with `sslpassword`, is refused. A `key=value` string must name its database with one plain `dbname=`. Every connection uses `--no-password`. Put `sslmode=` in it to require TLS |
| `RESTORE_MEDIA_DIR` | restore | target uploads root for `media` |
| `RESTORE_IDENTITY_FILE` | restore | `db`, `drill` and `media`: a file holding the age private key (`AGE-SECRET-KEY-PQ-1…`) that decrypts `.age` backup files. Wins over `BACKUP_ENCRYPTION_KEY_FILE` and `BACKUP_ENCRYPTION_KEY`. Unset with neither of those set, an encrypted file is refused. The key is never printed or put on a command line; decrypting needs `age` 1.3 or later ([details](#restoring-an-encrypted-backup)) |
| `RESTORE_KEEP_ADMIN` | restore | the email of the one platform admin whose account is **not** held. Required for `db` and `end-access` unless `RESTORE_KEEP_ACCOUNTS=1`; optional for `drill`. It must name exactly one account whose own role is admin (not a temporary grant), that is not erased and was not already held in the backup; otherwise `db` and `drill` hold nobody and exit 5, and `end-access` refuses before it changes anything. Printable ASCII, at most 254 bytes, one `@`, no space, quote or backslash. Never printed, and never put on a command line or into SQL text: it reaches `psql` through its environment, so it needs `psql` 15 or later ([who is held](#what-a-database-restore-ends-and-what-it-does-not)) |
| `RESTORE_KEEP_ACCOUNTS=1` | restore | `db`, `drill` and `end-access`: hold no account, and print a warning banner before and after. Only `1` is accepted, and not together with `RESTORE_KEEP_ADMIN`. For a routine restore only, such as rolling back to an older release ([details](#restore-without-holding-accounts)) |
| `RESTORE_CONFIRM=yes` | restore | `db`: skip the interactive confirmation. `end-access` never accepts it: it reads its phrase from stdin |
| `RESTORE_REQUIRE_CHECKSUM=1` | restore | `db`, `drill` and `media`: abort when there is no checksum sidecar (default: warn and continue for a dump, or a legacy single archive, with none). `db` and `drill` read it since #2877 ([details](#what-can-go-wrong-when-restoring-a-dump)) |
| `RESTORE_ALLOW_PARTS_WITHOUT_CHECKSUM=1` | restore | `media`: restore a `.partNN` set that has no sidecar (default: refuse, since a set without one is most likely from a killed run) |
