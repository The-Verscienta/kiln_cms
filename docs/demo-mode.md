# Demo mode — a public instance that resets itself

A **demo instance** is a Kiln that anyone may sign in to, as a shared **editor**
account, and that returns to a known-good state on a schedule. It is how
`demo.kilncms.dev` lets visitors try the editor without an install.

Demo mode is **hard off by default**. It is enabled by one variable, and even
then it refuses to run against anything that doesn't look like a demo (see
[the guard rails](#4-guard-rails)). The reset drops every table in the database it
points at, so it has to be *unable* to run anywhere else, not merely configured
not to.

The code is `KilnCMS.Demo` (`lib/kiln_cms/demo.ex`) and its five helpers under
`lib/kiln_cms/demo/` (`Blobs`, `Guard`, `LiveState`, `ResetWorker`, `Restore`).

## Set up a demo instance

A demo is its **own deployment**: its own app and its own Postgres (the
`pgvector/pgvector` image, like production), sharing nothing with production or
with the marketing site. Deploy it as described in [`deploy.md`](deploy.md),
with these differences.

1. **Name the database like a demo.** The name must contain `demo`, e.g.
   `kiln_demo`. This check has no override.
2. **Serve it at a demo host.** `PHX_HOST` must contain `demo`, e.g.
   `demo.kilncms.dev` (or be `localhost` while you try it locally).
3. **Give `BACKUP_DIR` a persistent volume** (default `/var/backups/kiln`).
   The golden snapshot lives there, and without a volume a redeploy loses it.
   A boot with a migration pending also dumps the demo database there first,
   as on any deployment
   ([The backup before migrations](deploy.md#the-backup-before-migrations)).
   Each reset replaces that database from the snapshot anyway; set
   `BACKUP_BEFORE_MIGRATE=false` if you don't want the dump.
4. **Keep media somewhere that survives an upgrade.** The golden content's
   images must still exist after every image upgrade. The Local adapter writes
   inside the release (`/app/lib/kiln_cms-<version>/priv/uploads`), a path that
   changes with each version, so prefer object storage with **a bucket of the
   demo's own** — never production's (see [Media](#3-media)).
5. **Set the demo variables** (full rows in
   [`environment-variables.md`](environment-variables.md#demo-mode)):

   ```bash
   KILN_DEMO_RESET=confirm          # the sentinel — `true` does NOT enable it
   KILN_DEMO_RESET_CRON="0 * * * *" # optional; hourly is the default
   ```

   Leave the outbound integrations unset: no `MAIL_MODE`/`SMTP_*` (mail is inert
   anyway), no LLM provider keys, no `KILN_VAPID_*`, no Unsplash key. Visitors
   are strangers, and each of those spends your money or sends in your name.
6. **Boot it, sign in as the admin** (*First admin — bootstrap* in [`deploy.md`](deploy.md)),
   create the shared account with role **editor**, and curate the demo
   content: pages, media, a few drafts worth editing.
7. **Capture the golden snapshot** from inside the running container:

   ```bash
   /app/bin/kiln_cms rpc 'KilnCMS.Demo.capture_golden!()'
   ```

   It prints `Golden snapshot of kiln_demo@<host> written to <path>`. If it
   refuses because media files are missing, see
   [When the capture refuses](#when-the-capture-refuses).

8. **Run one reset by hand** to prove the round trip before the schedule does:

   ```bash
   /app/bin/kiln_cms rpc 'KilnCMS.Demo.reset!()'
   ```

9. Publish the shared account's email and password wherever visitors will find
   them (the marketing site). The console and the sign-in page show a strip
   naming the deployment `demo` and when it next resets.

## What a reset does

```
guard ─ read golden ─ render SQL ─ note current media keys
  │
  ▼
quiesce   gate mounts + collab, close documents, pause + drain Oban, evict sockets
  │
  ▼
restore   wipe + golden snapshot, ONE transaction — a failure changes nothing
  │
  ▼
reconnect the pool ─ evict again ─ flush caches ─ migrate ─ reap media
  ─ check golden media ─ flush
  │
  ▼
resume    always, even after a failure
```

A reset that is refused, or that fails before the restore commits, leaves the
demo exactly as it was.

## Design decisions

### 1. Snapshot mechanism: a golden `pg_dump`, restored atomically

The alternative was an in-app truncate-and-reseed. It was rejected because the
demo's content is curated by hand in the editor (pages, media, drafts, and
their history), and a seed script would have to reproduce all of it and keep
pace with every schema change. A dump captures whatever the operator built,
with no code to maintain.

How the restore works (`KilnCMS.Demo.Restore`):

- **One transaction.** `pg_restore --file` renders the archive to SQL, and
  `psql --single-transaction` applies a wipe script and that SQL together. If the
  restore fails partway (corrupt archive, lock timeout, full disk), the wipe
  rolls back with it.
- **Restore, then migrate.** The wipe drops everything in `public`, including
  tables the snapshot has never heard of, so an old snapshot restores cleanly.
  `Ecto.Migrator` then brings it up to the running code's schema. This is why
  it is a wipe and not `pg_restore --clean`: `--clean` drops only the archive's
  own objects, which would leave every newer table in place, and the `migrate`
  would then fail creating a table that already exists.
- **Extensions are left alone.** Objects owned by an extension (`vector`,
  `pg_trgm`, `citext`) survive the wipe, and the archive's `EXTENSION` entries
  are skipped. `vector` isn't a trusted extension on every build, so
  re-creating it could need a superuser the demo's role doesn't have.
- **Inside the live node.** The Oban job runs in the serving node, so that node
  can quiesce its own sockets, documents, queues and caches around the restore.
  A separate process could not reach any of them.
- **Never restored:** the rows of `tokens` (so a captured session, the
  operator's own included, is never resurrected), `api_keys` and
  `invitations` (so a key or invitation from capture time, including one
  revoked or withdrawn since, never comes back), and `oban_jobs` and
  `oban_peers` (so jobs queued at capture time don't run against today's
  data).

### 2. Live state during a reset

The danger is not a request that fails while the restore runs. It is state
from *before* the restore being written *into* the restored database. Postgres
makes that easy: a write that blocked on the restore's locks lands in the new
table once they are released. So each holder of pre-reset state is stopped
first (`KilnCMS.Demo.LiveState`):

| Live state | What the reset does |
|---|---|
| **Collaborative documents** (`KilnCMS.Collab.DocServer`) | Closed before the restore. Their write-back lands in the database about to be replaced. None may open until the reset ends; the editor falls back to solo editing. |
| **LiveView sessions** | Every user's sockets are evicted just before the restore, and again after it. While the reset runs, a signed-in page refuses to mount and redirects to sign-in with *"The demo is being reset. Sign in again in a moment."* |
| **User sessions / tokens** | `tokens` restores empty, so every visitor signs in again after a reset. |
| **API keys and invitations** | `api_keys` and `invitations` restore empty. An API key used against the demo stops working at each reset and has to be created again, and a pending invitation has to be sent again. |
| **In-flight Oban jobs** | All queues are paused cluster-wide, and running jobs get 30 s to finish. A job still running after that is left alone and reported, because killing it mid-write is worse than a stale write the next reset removes. Queues resume afterwards. |
| **Delivery caches** | `KilnCMS.Cache.flush_delivery/0` (every node) runs after the restore and again after the migration, and the host→org cache is cleared. |
| **Pooled DB connections** | Recycled (`Ecto.Adapters.SQL.disconnect_all/2`), because their prepared statements and cached type OIDs refer to replaced tables. |
| **Rate limits** | Per-account sign-in throttles are forgotten. Everyone shares the demo account's failure budget, and anyone can spend it on purpose. Per-IP buckets are kept: they belong to the visitor, not the data, and expire on their own. |

### 3. Media

A restore rewinds the `media_items` rows but not the files they point at, and
that fails in two directions. Visitors' uploads leak, and worse, a visitor who
purges a golden image or rotates one (which regenerates and deletes its
variants) deletes files the golden snapshot still references.

So in demo mode `KilnCMS.Storage.delete/1` and `delete_private/1` don't delete.
They record the key in `deferred-deletes` beside the golden snapshot. The reset
then deletes:

    (keys the pre-reset database referenced ∪ deferred keys)
      − keys the restored golden database references

A file the golden snapshot references is never deleted. Storage is never
*listed*: only keys Kiln itself recorded are candidates, so a demo that
mistakenly shares a bucket deletes nothing another deployment wrote. The one
leftover is an upload that failed before any row or deferral recorded it, the
same residue production has.

The opposite failure is a golden snapshot whose rows point at files the store
never had, or no longer has: every reset then restores broken images, and the
restore itself succeeds (#2155). So `capture_golden!` reads one byte of every
file the database references in the operator's store and refuses to capture
while any is missing, naming them. Re-upload or delete those media items, or
pass `allow_missing_media: true` to capture anyway. Each reset runs the same
check against the restored database and logs what is missing (`media files
missing` in `reset!`'s summary). A file that couldn't be checked (a timeout, a
`5xx`, a `403`) is reported but never counted as missing. Image-backend files
and a site's own store aren't checked: golden media isn't kept in either.

### 4. Guard rails

`KilnCMS.Demo.Guard` re-checks at **every** reset, not once at boot:

- **The sentinel.** `KILN_DEMO_RESET=confirm`. `true` is refused like a typo (the
  `KILN_STAGING_SCRUB` convention) and reported in the boot-time config
  warnings.
- **The database name contains `demo`.** No override.
- **The served host (`PHX_HOST`) contains `demo`** or is `localhost`. A
  production node given a demo `DATABASE_URL` by copy-paste still refuses.
- **The tools connect where the app does.** `pg_restore`/`psql` use a URL, which
  `BACKUP_DATABASE_URL` can point anywhere, so that URL's host and database
  must match the Repo's. It is the in-app backup's URL, so `ecto://` works,
  the password travels as `PGPASSWORD`, and a `key=value` string with a
  password, a URL with `sslpassword` (a client key's passphrase, which
  libpq can only read from the command line), or one whose query spells
  `password` in another case (`PASSWORD`, which libpq doesn't read), is
  refused
  ([backups.md](backups.md#which-database-url-the-backup-tools-accept-2719)).
  The tools' TLS follows the app's `DATABASE_SSL` and
  `DATABASE_SSL_CACERTFILE` unless that URL sets `sslmode`
  ([backups.md](backups.md#how-the-backup-tools-choose-tls-2830)).
- **The snapshot came from a demo database.** Its archive header names the
  database it was dumped from, and that name must contain `demo`. Restoring a
  production backup here would publish production's accounts, password hashes
  included.
- **The tools exist:** `pg_dump`, `pg_restore`, `psql` (the image ships
  `postgresql-client-18`).

A refusal cancels the scheduled job with the reason. A reset that tried and
failed errors the job, so alert on that.

### 5. Trigger

- **On a schedule:** `KILN_DEMO_RESET_CRON` (hourly by default; `false` keeps
  demo mode but only allows manual resets). `KilnCMS.Demo.ResetWorker` runs on
  its own `:demo` queue, with one worker, started only in demo mode.
- **By hand, on the running node** (the normal manual path):
  `/app/bin/kiln_cms rpc 'KilnCMS.Demo.reset!()'`.
- **By hand, with the app stopped** (first boot, or a pre-deploy command):
  `/app/bin/kiln_cms eval 'KilnCMS.Release.reset_demo()'`. This runs the same
  guards, but there is no live node to quiesce, so don't use it while the app
  is serving.

Visitors see when the next reset is due: the environment strip reads
**Environment: demo · resets in 23 minutes**, on the sign-in page too. A demo
is labelled `demo` unless `KILN_ENV_LABEL` says otherwise.

### 6. Outbound side effects

A public demo lets anyone trigger whatever a visitor can reach, so:

- **Mail is inert.** Demo mode replaces the mailer with `Swoosh.Adapters.Logger`
  whatever `MAIL_MODE` says, which logs the recipient and delivers nothing. That
  covers newsletters, form notifications, invitations and password resets.
- **Federation is off**, whatever `KILN_FEDERATION_ENABLED` says.
- **IndexNow never submits**, whatever `KILN_INDEXNOW` says: visitors' pages
  would otherwise be sent to search engines under the demo's host.
- **The operator's job:** webhooks, social posting, Web Push, outbound link
  checking and LLM features are all configured by an admin or through
  environment keys. Leave them out of the golden snapshot and the demo's
  environment. The shared account is an editor and can't configure them.

### 7. Credentials for the shared account

Every visitor signs in as the same account, so a visitor who changed its
password, or turned on two-factor with an authenticator only they hold, would
lock everyone else out until the next reset. While demo mode is on, a
**non-admin** can't change how an account signs in:

| Refused | Action |
|---|---|
| Change the password | `User.change_password` |
| Turn on two-factor | `User.setup_totp`, `User.confirm_totp` |
| Turn it off, or mint new recovery codes | `User.disable_totp`, `User.regenerate_totp_recovery_codes` |
| Add or remove a passkey | `Passkey.register`, `Passkey.destroy` |

Each refusal is `KilnCMS.Accounts.Errors.DemoAccountLocked` (forbidden-class):
*"this is a shared demo account — its password and sign-in methods can't be
changed"*. It is a validation on each action
(`KilnCMS.Accounts.Validations.NotDemoSharedAccount`), not a check in the
settings page, so it holds for every caller, including the WebAuthn ceremony,
which writes the passkey with `authorize?: false`. `/editor/settings`
and `/account/two-factor` both hide those forms (the passkey and authenticator
sections on the account page) and show the same sentence in their place.

- **Admins are exempt.** The operator curates the demo as an admin, and can
  still repair the shared account from the console, their own account
  included.
- **A call with no actor passes.** That is a system call (`rpc`, `eval`), made
  by whoever operates the node.

Some things were already out of the shared account's reach, demo or not:

- **Its email.** No action lets an account change its own email.
- **API keys.** Minting, listing and revoking them is admin-only.
- **A password reset by email.** Mail is inert on a demo, so the reset link
  never reaches anyone.

## Refreshing the golden snapshot

Edit the content on the demo (sign in as the admin, right after a reset), then
capture again. The previous snapshot is replaced only once the new one has
verified:

```bash
/app/bin/kiln_cms rpc 'KilnCMS.Demo.capture_golden!()'
```

It refuses if any media item references a file that isn't in storage
([Media](#3-media)).

The capture's `pg_dump` gives up on a table lock after
`BACKUP_LOCK_WAIT_SECONDS` (default 600), and the error then reads "pg_dump
waited longer than BACKUP_LOCK_WAIT_SECONDS (600 s) for a table lock"
([backups.md](backups.md#when-pg_dump-waits-for-a-table-lock-2844)).

Upgrading Kiln does **not** require a new snapshot, because every reset migrates
it forward. Recapture when you want the demo content itself to change.

### When the capture refuses

Before it dumps anything, `capture_golden!` checks that every media file the
database references is in the operator's store. If any is missing, it raises
and leaves the previous snapshot in place:

```text
Refusing to capture: 2 media file(s) the database references are not in storage, so every reset would restore broken images: <key>, <key>. Re-upload or delete those media items, or pass `allow_missing_media: true` to capture anyway.
```

The message lists up to ten storage keys, then `… and N more`. To fix it:

1. Sign in to the demo as the admin and open the media library
   (`/editor/media`). The items whose files are missing show blank. Check the
   **Trash** tab too: the check counts trashed items, because a reset restores
   them along with everything else.
2. For each one that the demo content needs, upload the file again as a new
   item and point the content at it. A media item's file can't be replaced in
   place.
3. Delete each broken item, then open **Trash** and choose **Delete
   permanently** on it. An item only moved to the trash still fails the check.
4. Capture again with the same `rpc` command.

To capture anyway, knowing those images will be broken after every reset:

```bash
/app/bin/kiln_cms rpc 'KilnCMS.Demo.capture_golden!(allow_missing_media: true)'
```

It prints `Warning: capturing with missing media files: …` and captures.

Two warnings print without stopping the capture:

- `Warning: couldn't check N media file(s): …` names files the store didn't
  answer for (a timeout, a `5xx`, a `403`). They aren't counted as missing, so
  a store that is down can't be mistaken for an empty one. Check the store,
  then capture again if you want the check to cover them.
- `Warning: couldn't list media files to check them: …` means the query for
  the media keys failed, so nothing was checked.

After a reset, a non-zero `media files missing:` line in `reset!`'s summary,
or the logged error `Demo reset: the golden snapshot references N media
file(s) that are not in storage`, means the snapshot itself points at missing
files. The reset still completed. Fix the media items as above, then capture
again.

## Known limits

- **The shared account is shared.** What would lock other visitors out is
  refused ([its credentials are fixed](#7-credentials-for-the-shared-account)),
  but the rest of what it can change about itself is anyone's until the next
  reset: its display name (the byline on content it publishes) and its
  notification preferences (inert, since mail is).
- **A reset takes the editor away for a few seconds.** Requests during the
  restore may fail. Visitors land on sign-in afterwards.
- **One node.** The drain and the deferred-delete log are node-local. The other
  steps reach every connected node, but a demo is expected to be one container.
- **`public` schema only.** Kiln keeps everything there. An object in another
  schema makes the restore fail, and roll back.

## Cross-references

- [`environment-variables.md`](environment-variables.md#demo-mode):
  `KILN_DEMO_RESET`, `KILN_DEMO_RESET_CRON`, `KILN_DEMO_GOLDEN_PATH`.
- [`staging-environments.md`](staging-environments.md): the other destructive,
  guarded operation, whose conventions this follows.
- [`backups.md`](backups.md): `BACKUP_DIR`, the client tools, and their version
  pin.
