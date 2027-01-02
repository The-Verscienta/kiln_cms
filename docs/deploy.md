# Deploying Kiln

How to run Kiln in production, from nothing: the environment it needs, the
image, what happens at boot, which health endpoint to point what at, how to get
the first admin, and where backups and the optional infrastructure fit. This is
the standing guide; the checklists that used to be the only deploy material
are kept under *Audits & release checklists*: `deploy-p2.md` and
`deploy-p3.md` are rehearsal notes for specific feature batches (history), and
`deploy-staging.md` / `deploy-write-visual-editing.md` are still the operator
checklists for turning those two features on — all four assume you already
have a running Kiln, which is what this guide gets you to.

Kiln is **one OTP release plus Postgres**. It serves its own public site and
the editor console, runs background jobs on Oban (Postgres-backed — no broker),
and caches in-process — so a working deployment is a container and a database.
Everything else in this guide is optional.

**Where the other operations guides fit:**

| Question | Guide |
|----------|-------|
| What does every environment variable do? | [`environment-variables.md`](environment-variables.md) — the canonical, per-variable table. This guide names only the ones a deploy *needs*. |
| What must be backed up, and how do I restore? | [`backups.md`](backups.md) |
| How do I cut and stamp a release, and move a project to it? | [`releasing.md`](releasing.md) |
| Which health endpoint feeds which alert? | [`observability.md`](observability.md) |
| Pool sizing, Oban queues, load testing? | [`performance.md`](performance.md) |
| A throwaway copy of production for rehearsal? | [`staging-environments.md`](staging-environments.md) |
| A public "try the editor" instance that resets itself on a schedule? | [`demo-mode.md`](demo-mode.md) — its own app and database; hard off unless `KILN_DEMO_RESET=confirm` |
| Media on object storage with a CDN? | [`media-pipeline.md`](media-pipeline.md#production-storage-and-cdn) |
| Typo-tolerant search? | [`meilisearch.md`](meilisearch.md) |

## The short version

1. Build the image from the [`Dockerfile`](https://github.com/The-Verscienta/kiln_cms/blob/main/Dockerfile) (or pull one you
   built in CI).
2. Provide Postgres 17 with the `vector` extension available — the
   `pgvector/pgvector:pg17` image is a drop-in.
3. Set `DATABASE_URL`, `SECRET_KEY_BASE`, `TOKEN_SIGNING_SECRET`, `PHX_HOST`,
   and `PHX_SERVER=true`.
4. Start the container. It runs pending migrations, then serves on `PORT`
   (default `4000`).
5. Put a TLS-terminating reverse proxy in front on 443, and list its address in
   `TRUSTED_PROXIES`, a private one too, so the app sees real client addresses.
6. Create the first admin at `/setup` ("First admin", below).
7. Point your restart-triggering healthcheck at `/live` and your load balancer
   or uptime monitor at `/up`.
8. Schedule backups before you have anything to lose: host cron running
   [`scripts/backup.sh`](../scripts/backup.sh), or an in-app schedule on the
   **Schedule** tab of **Backups**
   ([Backups](#backups), below).

[`docker-compose.prod.yml`](../docker-compose.prod.yml) at the repository
root does steps 1–4 as a reference; the rest of this document explains each
step and the decisions behind it.

## Required environment

Three variables **raise on boot** when missing; two more are effectively
required because their defaults are wrong for any real deployment. Every
variable is documented in full in
[`environment-variables.md`](environment-variables.md#required-3) —
this is the deploy-time summary.

| Variable | What it is | How to produce it |
|----------|------------|-------------------|
| `DATABASE_URL` | Postgres connection string, `ecto://USER:PASS@HOST/DATABASE`. **Raises if missing.** | From your database provider. TLS is on by default (`DATABASE_SSL`, `DATABASE_SSL_CACERTFILE` — see [database TLS](#database-tls)). |
| `SECRET_KEY_BASE` | Signs and encrypts session cookies and other secrets. **Raises if missing.** | `mix phx.gen.secret` (any 64+ random bytes). A production boot warns, without printing it, when the value looks weak: copied from `config/dev.exs` or `config/test.exs`, under 64 bytes, too little entropy, or repeating itself ([what to do](secrets-rotation.md#when-the-boot-log-says-the-value-is-weak)). **Back it up with the database** — DKIM keys and other encrypted-at-rest values are unreadable without the same one, so restoring a dump under a new key loses them ([backups.md](backups.md#what-must-be-backed-up)). |
| `TOKEN_SIGNING_SECRET` | Signs authentication tokens (AshAuthentication). **Raises if missing.** | `mix phx.gen.secret`. Rotating it signs every user out. |
| `PHX_HOST` | The public hostname — used to generate absolute URLs (links, emails, feeds) *and* to validate the Origin of LiveView and channel sockets. Defaults to `example.com`, so with it unset links are wrong and **the editor's live sockets refuse to connect**. | A bare hostname (`cms.example.com`). A `https://` prefix or trailing `/` is stripped, but don't rely on it. Serving on more than one host? Add the extras to `CHECK_ORIGINS`. Public links (sitemap, feeds, canonical tags, newsletter emails) use `https://<PHX_HOST>` too; set `PUBLIC_BASE_URL` only if the public site is served from a different origin. |
| `PHX_SERVER` | Tells the release to start the HTTP listener. Without it the release boots, runs migrations, and answers `bin/kiln_cms rpc` — and serves nothing. | The image's boot command runs `bin/server`, which sets `PHX_SERVER=true` for you. Set it yourself if you invoke `bin/kiln_cms start` directly. Off-spellings (`false`/`0`/`no`/`off`) keep it off; anything else, including blank, starts it. |

Two more that a real deployment almost always wants:

- **`PORT`** (default `4000`) — the port the app listens on. The public URL is
  hardcoded to `https`/443; the expected topology is a TLS-terminating proxy on
  443 forwarding to `PORT`. A whole number from 1 to 65535, spaces around it
  ignored. A blank `PORT=` (what compose passes through for a variable the
  host never set) keeps `4000` silently; anything else it can't read, such as
  `4000/tcp` or `80800`, keeps `4000` and warns at boot: "PORT is set to an
  unrecognized value ("80800"); keeping the configured default. Use a whole
  number from 1 to 65535." `POOL_SIZE`, `SMTP_PORT` and `S3_ENDPOINT_PORT`
  behave the same way with their own defaults (10, 587, 443). Before 1.13 any
  of these four crashed boot instead
  ([environment-variables.md](environment-variables.md#server-and-networking)).
- **`TRUSTED_PROXIES`** — comma-separated CIDRs of the reverse proxy in front
  (Coolify, Traefik, nginx, a cloud load balancer). Unset behind a proxy, every
  request looks like it came from the proxy, so every rate-limit bucket
  collapses into one counter for the entire internet and the per-IP
  brute-force protection on `/sign-in` stops being per-IP. Nothing errors —
  the app logs a warning once. When visitors connect to the app directly, set it
  to `none`; a CDN or load balancer in front counts as a proxy even with a public
  address, so not there ([No proxy at all](deploy-platforms.md#no-proxy-at-all)). List **every** hop, the Docker network and other
  private ranges included: only a listed address counts as a proxy. List the
  proxies' own addresses rather than a whole `10.0.0.0/8`, because a visitor
  whose address is inside a listed range is taken for a proxy. Kiln reads
  the visitor's address from `X-Forwarded-For`; if your proxy writes another
  header instead, name it in **`TRUSTED_PROXY_HEADER`**. Steps and a check are in
  [Behind your own proxy](deploy-platforms.md#behind-your-own-proxy). On Fly.io, Railway
  or DigitalOcean App Platform, set **`CLIENT_IP_HEADER`** instead; see
  [`deploy-platforms.md`](deploy-platforms.md#client-addresses-and-rate-limiting).

Generate the two secrets once, store them in your secret manager, and never
regenerate `SECRET_KEY_BASE` on an existing deployment.

```bash
mix phx.gen.secret   # SECRET_KEY_BASE
mix phx.gen.secret   # TOKEN_SIGNING_SECRET
```

(No checkout to hand? `openssl rand -base64 64 | tr -d '\n'` produces an
equivalent value.)

### Database TLS

The Postgres connection uses `ssl: true` by default. Set `DATABASE_SSL=false`
only for a provider that genuinely cannot offer TLS — a Postgres container on
the same private compose network is the usual case, and the reference compose
file does exactly that. Point `DATABASE_SSL_CACERTFILE` at the provider's CA
bundle to verify the server certificate; without it the connection is
encrypted but skips peer verification.

The in-app backup and the demo reset run `pg_dump` and `psql` with the same
choice: TLS required when `DATABASE_SSL` is on, and the server verified
against `DATABASE_SSL_CACERTFILE` when it is set, unless the database URL
sets `sslmode` or `PGSSLMODE` is set. `scripts/backup.sh` on the host does
not read `DATABASE_SSL`, so put `sslmode=require` (or `verify-full`) in the
`DATABASE_URL` cron gives it
([How the backup tools choose TLS](backups.md#how-the-backup-tools-choose-tls-2830)).

## Building the image

The [`Dockerfile`](https://github.com/The-Verscienta/kiln_cms/blob/main/Dockerfile) is a multi-stage build: an `hexpm/elixir`
builder compiles the release (with `mix assets.deploy` — there is no separate
front-end build to deploy; the app *is* the site), and a slim Debian runner
carries only the release plus the native libraries it shells out to — libvips
for image processing, `qpdf` for PDF metadata stripping, `postgresql-client-18`
so in-app backups can run `pg_dump`, and a pinned `rclone` for their off-site
copy (downloaded in its own build stage and checked against a SHA-256 in the
`Dockerfile`; `rclone version` in the container names it). Nothing in the runner is optional to the
build, and the versions of Elixir/OTP restate `.tool-versions` (the source of
truth; `mix kiln.toolchain.check` fails when they drift).

Build with the commit and date stamped, so a running instance can say what it
is on `/editor/system`:

```bash
docker build \
  --build-arg GIT_SHA="$(git rev-parse HEAD)" \
  --build-arg BUILD_DATE="$(date -u +%Y-%m-%dT%H:%M:%SZ)" \
  -t kiln:local .
```

Both build args are optional — an image without them boots and reports its
version, it just can't name the commit. See
[`releasing.md`](releasing.md#build-stamping).

A PaaS that builds from the Dockerfile can't run `$(git rev-parse HEAD)`. For
Coolify, turn on the application's **Include Source Commit in Build** setting:
Coolify then passes the deployed commit as the `SOURCE_COMMIT` build arg, and
the Dockerfile uses it whenever `GIT_SHA` isn't set, so every Redeploy records
its commit. The build date has no equivalent; leave it unset or set
`BUILD_DATE` as a build variable yourself.

Four things about the build worth knowing before you size a build host:

- **Peak RAM is `mix deps.compile`**, not the app compile. The Ash ecosystem
  compiles in one BEAM, and the Dockerfile caps the build BEAM to two
  schedulers so a small host isn't OOM-killed. The ML stack
  (Nx/Axon/Bumblebee/EXLA) is only in a `--build-arg KILN_ML=1` build, which
  compiles it in its own `RUN` first. A 2 GB build host is marginal for the
  default build; 4 GB is comfortable.
- **Builder and runner are both Debian trixie, and must stay on an OpenSSL of
  3.5 or later** (#3817). OTP's crypto decides what it supports when it is
  compiled: built on bookworm's OpenSSL 3.0 it has no ML-KEM, so every
  connection the release opens (Postgres, storage, webhooks, mail, SSO,
  SFTP) falls back to classical key exchange with no error. The runner stage
  checks the shipped release and fails the build when ML-KEM, the TLS group
  `x25519mlkem768` or the SSH key exchange `mlkem768x25519-sha256` is
  missing. It also fails without ML-DSA-65, which signs
  [published content](provenance.md#manifests-with-two-signatures) beside RSA and
  which operator single sign-on needs
  for [`OIDC_ID_TOKEN_ALG=ML-DSA-65`](sso.md#accept-id-tokens-signed-with-ml-dsa-65).
  The step prints `post-quantum key exchange verified on <OpenSSL version>;
  ML-DSA-65 available` when it passes. If you move `DEBIAN_VERSION` or build from your
  own base image, keep it on trixie or later. The runner was trixie before
  the builder was, because bookworm's `qpdf` predates the options PDF
  stripping needs. What the release then offers, and how to check the other
  end of each link, is in
  [Post-quantum key exchange](security-posture.md#post-quantum-key-exchange).
- **The build downloads release assets, and waits out a short outage.** The
  precompiled NIFs of y_ex, lazy_html and vix (and tokenizers in a `KILN_ML=1`
  build), vix's libvips tarball and the tailwind binary come from GitHub's
  release CDN, and the esbuild binary from the npm registry. The builder has
  no toolchain to build them from source. The steps that fetch them (each
  `mix deps.compile`, and the tailwind and esbuild installs) run under
  `rel/docker/retry_download.sh`. When a step fails with a download error in
  its output, the script runs it again after 15, 30, 60 and 120 seconds, five
  attempts in all. Any other failure, such as a compile error, still fails at
  once. So an outage of up to about 4 minutes no longer fails the build, but
  each of those steps can wait that long before it reports a failure. A
  download that can never succeed (a 403 or a 404) is retried as well, so it
  also fails about 4 minutes in. Each retry prints a
  `::warning::retry_download.sh:` line, and CI's image jobs show it as an
  annotation on the run.
- **You can tune the retries with two build args.** `KILN_FETCH_ATTEMPTS` is
  the number of attempts in all (default 5). `KILN_FETCH_BACKOFF` is the first
  wait in seconds, which doubles after each attempt (default 15). Pass either
  one only to change it:

  ```sh
  # Fail fast, for example in a CI job with a tight timeout: 3 attempts,
  # waiting 10 s and then 20 s.
  docker build --build-arg KILN_FETCH_ATTEMPTS=3 --build-arg KILN_FETCH_BACKOFF=10 -t kiln_cms .
  ```

  `KILN_FETCH_ATTEMPTS=1` turns the retries off. Both must be whole numbers,
  or the first step that runs the script fails at once with an error naming
  them. They are build args of the builder stage only, so the image you run
  carries neither. Changing either one rebuilds every layer from the dependency
  compile on, so on a host with a warm build cache, leave them alone unless
  you need them.

The build is the same wherever it runs — a `docker build` on your laptop, a
CI job, or a PaaS that builds from the Dockerfile (Coolify does exactly that
on Redeploy). Nothing about the image is host-specific: every deployment
difference is environment.

## What happens at boot

The image's `CMD` is:

```sh
/app/bin/migrate && /app/bin/server
```

1. **`bin/migrate`** runs `KilnCMS.Release.migrate/0`: a database backup
   first, when a migration is pending (below), then every pending Ecto
   migration, up. It runs **unconditionally on every boot**, so there is no
   separate "run migrations" step to forget on a fresh target or after a failed
   build (a platform's pre-deploy hook typically only runs inside an
   already-running container, which is a no-op precisely when you need it).
   `Ecto.Migrator` serialises concurrent runs with a lock on
   `schema_migrations` (ecto_sql's default `:table_lock`), so this stays safe
   when several replicas start at once: one migrates, the others wait, then
   all serve. During a rolling deploy the old release keeps serving against
   the migrated schema; the expand/contract policy that keeps that safe, and
   what zero-downtime does and does not cover, are in
   [`releasing.md`](releasing.md#migrations-expand-migrate-contract).
2. **`bin/server`** sets `PHX_SERVER=true` and starts the release. The Ash
   stack (plus Nx/Axon/Bumblebee in a `KILN_ML=1` image) is not fast to
   cold-boot; the image's healthcheck allows a generous start period for it
   (below).

The image also ships **`bin/backup`**, which boot doesn't run: it lists,
starts, verifies and reports on backups, and checks one before a manual
restore (`bin/backup preflight`), from a shell in the running container
(`docker compose -f docker-compose.prod.yml --env-file .env.prod exec app bin/backup list`).
See [Backups from the command line](backup-cli.md).

And **`bin/upgrade-policy`**, which boot doesn't run either and an operator
has no reason to: an updater runs it from the image, with no environment
and no network, to decide whether the site may move to another release. It
is Experimental until an updater ships. See
[The policy command](releasing.md#the-policy-command).

A boot failure is loud. The three required variables raise with a message
naming the variable; a `:prod` release with `dev_routes` enabled refuses to
boot (it would expose `/admin`, LiveDashboard and the mailbox unauthenticated);
`S3_BUCKET` without `S3_PUBLIC_BASE_URL` raises; and so on. If the container
exits immediately, `docker logs` (or the platform's deploy log) has the reason
on the last lines.

Rolling back a migration is a manual step and never automatic, and because
every boot re-runs `bin/migrate`, the order matters:

1. **Stop the app** (`docker compose -f docker-compose.prod.yml --env-file
   .env.prod stop app`). A running or restarting container would re-apply the
   migration you are about to undo.
2. **Run the rollback from the image that contains the migration** — the
   *new* one, not the one you are rolling back to. `Ecto.Migrator` only sees
   migration files present in the image, so an older image would silently
   skip the newer migration and report success:

   ```bash
   docker compose -f docker-compose.prod.yml --env-file .env.prod \
     run --rm --no-deps app /app/bin/kiln_cms eval \
     'KilnCMS.Release.rollback(KilnCMS.Repo, <version>)'
   ```

   `<version>` is the timestamp prefix of the migration to undo (the file name
   in `priv/repo/migrations/`), and `to:` is **inclusive**: everything at or
   after that version is rolled back, so name the oldest one you want undone,
   not the one you want to return to.

   A migration can refuse, when undoing it would destroy something that has no other
   copy. The error says what, and what to do instead.
3. **Then** switch the image tag back and start.

If a migration failed partway and undoing it isn't enough, the boot's own
backup holds the database as it was just before: the deploy log names it
(`Migrations FAILED. The database as it was before them is backup <stamp>`),
and [Restore after a failed migration](backups.md#restore-after-a-failed-migration)
restores it.

Read the release's `### Upgrade notes` and `### Breaking` sections in
[`CHANGELOG.md`](../CHANGELOG.md) before an upgrade — those sections say whether a migration rewrites or drops
data, which is what decides whether rolling the image back is enough. A release
can also need a command run before you switch the image back. The one that
encrypts webhook URLs (#2794) does, or the older release finds none to deliver to:
[Rolling back past encrypted webhook URLs](releasing.md#rolling-back-past-encrypted-webhook-urls).

### The backup before migrations

When a migration is pending, `bin/migrate` first dumps the database into
`BACKUP_DIR` and pins the dump with a `.keep` marker until the migrations
succeed (#2228). The full behavior, its settings and its log lines are in
[Backups before risky operations](backups.md#backups-before-risky-operations-2228).
What it means for a deploy:

- **A failed backup stops the boot.** `bin/migrate` prints
  `Pre-migrate backup FAILED:` with the cause, exits 1, and **no migration
  runs**; because of the `&&`, `bin/server` never starts. When Kiln has no
  sentence for the cause ("The backup failed (*kind*)."), the line goes on
  with `Detail:` and the error itself, up to 1,000 characters, with any
  credential in it shown as `***` (#3842). Fix the cause and deploy again. To let one deploy through anyway, set
  `BACKUP_BEFORE_ALLOW_FAILURE=migrate` (the backup is still tried); to turn
  the backup off, `BACKUP_BEFORE_MIGRATE=false`. Only `BACKUP_ENABLED=false`
  and `BACKUP_BEFORE_MIGRATE=false` skip it, a boot with nothing pending takes
  none, and neither does the first boot of a fresh database.
- **Boot time grows with the database.** The dump runs before HTTP is up, so
  the health check's start period has to cover it as well as the
  migrations. The image's `HEALTHCHECK --start-period=60s` and the
  `grace_period = "120s"` in `fly.toml` are unchanged. With a large database,
  either raise them (and a Kubernetes `startupProbe`'s
  `failureThreshold × periodSeconds`), or run
  `bin/backup run --components db --wait` on the running node right before
  you deploy: a boot within `BACKUP_BEFORE_MIGRATE_REUSE_MINUTES` (10) of its
  finish reuses it instead of dumping again
  ([how](backups.md#take-the-backup-yourself-right-before-a-deploy)). That
  needs the new container to see the same `BACKUP_DIR`.
- **With backup encryption on, the dump is encrypted too.** It then needs
  about twice the room in `BACKUP_DIR` and some extra boot time, and a dump
  that can't be encrypted stops the boot rather than being kept in plaintext
  ([When encryption stops a backup](backups.md#when-encryption-stops-a-backup)).
- **A "can't be pinned" warning doesn't stop the boot.** The backup the boot
  reuses has a `.keep` that the boot can't rely on, such as a backup hold's.
  The migrations run, and no new dump replaces that backup. The warning
  prints the command that pins it
  ([what to do](backups.md#when-the-boot-cannot-rely-on-a-marker)). A marker
  that can't be made or read back does stop the boot.
- **`BACKUP_DIR` must be persistent.** The backup is written there only. On
  the container's own file system the boot warns
  ("WARNING: BACKUP_DIR is on the same file system as /…") and the backup is
  lost at the next restart or deploy. Mount a volume at `BACKUP_DIR`, or set
  `BACKUP_BEFORE_MIGRATE=false`.

Deployments that booted before and now stop at this step:

| Deployment | What the log says | Fix |
|---|---|---|
| A Postgres server newer than the image's `pg_dump` (18 since #3530) | `pg_dump failed (exit status 1).` then `pg_dump said: … server version mismatch` | An image with a client at least as new as the server, or `BACKUP_BEFORE_MIGRATE=false` (and back up another way), or `BACKUP_BEFORE_ALLOW_FAILURE=migrate` for one deploy |
| A Kubernetes pod with `readOnlyRootFilesystem: true` and no volume at `BACKUP_DIR` | `Could not write db/ in BACKUP_DIR (read-only file system).` | Mount a writable volume at `BACKUP_DIR`, or `BACKUP_BEFORE_MIGRATE=false`, or `BACKUP_BEFORE_ALLOW_FAILURE=migrate` for one deploy |
| A dump that takes longer than the startup probe allows | Nothing: the pod is killed mid-dump, and each restart starts the dump again | Raise the probe's budget, take the backup before the deploy (above), or `BACKUP_BEFORE_MIGRATE=false`. `BACKUP_BEFORE_ALLOW_FAILURE=migrate` helps only together with a `BACKUP_BEFORE_MIGRATE_TIMEOUT_MINUTES` below the probe's budget |
| `BACKUP_DATABASE_URL` set, on an image without `psql`, or pointing at a replica the role can't identify | `psql is not installed here …`, or `… on a server that started at another time (a replica, most likely) …` | Install `psql`; for a replica, `GRANT pg_monitor` to the role ([details](backups.md#which-database-the-pre-migrate-backup-dumps)), or `BACKUP_BEFORE_ALLOW_FAILURE=migrate` for one deploy |

A script that runs `bin/migrate` (or `KilnCMS.Release.migrate()`) against a
copy of the database, such as a staging clone, sets
`BACKUP_BEFORE_MIGRATE=false` in its environment: a release from before
this change ignores the variable, so the same line works with both.

## Health endpoints — `/live` vs `/up`

Kiln has three probes, and pointing the wrong one at the wrong consumer is the
one deploy mistake that makes a bad day worse:

| Endpoint | Answers | Checks the database? | Point this at |
|----------|---------|----------------------|---------------|
| `GET /live` | `200 OK` iff the endpoint is serving HTTP and search has warmed up after boot; `503 warming up` before that; connection refused otherwise | **No** | Anything that may **restart** the container on failure: Kubernetes/Swarm liveness, systemd watchdogs, an autoheal sidecar. The image's `HEALTHCHECK` (already wired) probes it — see the note below on what does and does not act on that. |
| `GET /up` | `200 OK` when the database is also reachable, else `503 database unavailable` (and `503 warming up` like `/live`) | Yes | Anything that decides whether to **route traffic here**: a load balancer's backend check, an uptime monitor, Kubernetes readiness. |
| `GET /ready` | JSON with `db`, `search` and Oban queue depth; 200/503 like `/up` | Yes | Monitoring and alerting sinks — [`observability.md`](observability.md) has the alert rules that read it. |

Why two: `/up` returning 503 on a database outage is exactly right for a load
balancer (stop sending users to a node that can't serve them) and exactly
wrong for a restart trigger — restarting the app on a database outage it
cannot fix only restart-storms every replica at the moment the platform is
already degraded (#816). `/live` is answered by an endpoint plug *ahead of*
tenant resolution (which itself reads the database), so it stays a pure "is
this process serving" signal even with Postgres down.

**All three hold traffic until search is warm** (#2166). The embedding and
reranker servings start after the endpoint, and a query that reached a fresh
node before they had compiled waited for them: one production search took
27.6 s around a deploy. Since then `KilnCMS.Search.Warmup` runs one search
through the servings after boot, and the probes answer 503 until it has. On
an install with semantic search and reranking off there is nothing to warm,
and the probes answer as soon as the endpoint does. The latch only ever opens,
so it cannot fail a running node, and `/live` can carry it without becoming a
restart storm. The warm-up gives up after 90 s (`config :kiln_cms,
KilnCMS.Search.Warmup, timeout:`), logs a warning and opens anyway. That is
inside the image's healthcheck window (a 60 s start period, then three 30 s
retries), so a model that never warms costs semantic results, not a restart
loop. A platform that waits for "healthy" before it moves traffic, like
Coolify, therefore swaps onto a node that answers search at speed.

Two things the image already handles, and that you must preserve if you
change either: the healthcheck probes `http://127.0.0.1:${PORT}/live`, and
that works because `config/prod.exs`'s `force_ssl` **excludes host
`127.0.0.1`** — without the exclusion `Plug.SSL` answers a 301 to https, and
`curl -f` treats a 3xx as success, so the check would pass without ever
seeing a 200. And the healthcheck asserts the container is *serving HTTP*, not
merely that the BEAM is alive: a container that booted without `PHX_SERVER`
runs migrations, answers rpc, serves nothing, and used to report healthy
forever (#647).

The `HEALTHCHECK` in the Dockerfile — `interval=30s timeout=5s
start-period=60s retries=3` — is what a plain `docker run` or Compose uses.
**Plain Docker and Compose only mark the container `unhealthy`; nothing
restarts it** — `restart:` policies react to the process exiting, not to
health. Who does act on it: **Swarm** restarts a task whose container
healthcheck fails, and an autoheal sidecar on Compose (e.g.
`willfarrell/autoheal`) does the same by watching that status. **Kubernetes
ignores the image `HEALTHCHECK` entirely** and only runs the probes you
declare — point liveness at `/live` and readiness at `/up` yourself. Coolify
uses the check to judge a deploy and to show status. Platforms with their own
health-check UI ignore the Dockerfile values; set the same path and a start
period of at least a minute there.

## First admin — bootstrap

Self-registration always lands on the `:viewer` role, so sign-up can never
escalate privileges, and there is no seed script in a production release.

**The easy path (#1317): visit `https://<PHX_HOST>/setup`.** While the
instance has no admin, a three-step wizard creates one — email + password,
an optional site name/colour/theme — and then sends you to sign-in. The page
gates itself on "no admin exists" (policy-enforced and race-safe, not just
hidden) and redirects home forever after, so it is safe to leave deployed.

The release-shell path below remains for headless bootstrap: promote a
registered user with authorization bypassed — once, and only for the first one.

1. Register your own account at `https://<PHX_HOST>/register`. (Want
   invite-only sign-up afterwards? `config :kiln_cms, :registration_enabled,
   false` is **compile-time** — set it in `config/config.exs` or a project
   overlay and rebuild the image; there is no environment variable for it.
   People then join by invitation: a platform admin enters their address on
   **Team** (`/editor/team`) and they set up an account from the emailed link.
   See [Invite someone to a site](account-administration.md#invite-someone-to-a-site).)
2. Attach to the **running** node and promote it:

   ```bash
   docker exec -it <container> /app/bin/kiln_cms remote
   ```

   ```elixir
   alias KilnCMS.Accounts

   user = Accounts.get_user_by_email!("you@example.com", authorize?: false)
   Accounts.manage_user_access!(user, %{role: :admin}, authorize?: false)
   ```

   Or one-shot, without a shell:

   ```bash
   docker exec -it <container> /app/bin/kiln_cms rpc 'KilnCMS.Accounts.manage_user_access!(KilnCMS.Accounts.get_user_by_email!("you@example.com", authorize?: false), %{role: :admin}, authorize?: false)'
   ```

   Both `remote` and `rpc` connect to the live, fully-started app — that is
   why they work. `bin/kiln_cms eval` boots a *separate* instance without the
   repo started, so don't use it for this. Use straight ASCII quotes.

3. Sign in; promote everyone else through the editor UI as that admin — no
   `authorize?: false` needed again. Make editors on the site's **Team** page
   (`/editor/team`), not by a platform role: everyone who signs up belongs to
   the site they signed up on, so `role: :editor` on the account does nothing
   for them, here or on **Accounts**. Only `:admin` works that way
   ([Change the platform role of an account](account-administration.md#change-the-platform-role-of-an-account)).

The same section in the
[README](https://github.com/The-Verscienta/kiln_cms/blob/main/README.md#creating-an-admin-user)
covers the development seed script and the platform variants (`fly ssh console`
and the like).

## Reverse proxy and TLS

The app listens on plain HTTP on `PORT` and expects a TLS-terminating proxy in
front on 443 — Kiln does not terminate TLS itself, and `force_ssl` redirects
plain-http requests on any host other than `localhost`/`127.0.0.1` to https.
Whatever the proxy — Coolify's Traefik, nginx, Caddy, a cloud load balancer —
it must:

- send **`X-Forwarded-Proto: https`** on every request. `config/prod.exs`
  runs `force_ssl` with `rewrite_on: [:x_forwarded_proto]`, so a request the
  proxy forwards as plain HTTP *without* that header is answered with a 301
  to `https://…` — which the proxy terminates and forwards again, forever
  (nginx does not add the header by default; Caddy and Traefik do);
- write `X-Forwarded-For` itself, appending the address that connected or
  replacing what the visitor sent (or write the header you name in
  `TRUSTED_PROXY_HEADER`), and be listed in `TRUSTED_PROXIES` (above), or rate limiting keys on the proxy's address and a site's
  [admin allowlist](admin-allowlist.md) sees everyone at the proxy's address
  (its page refuses to save a list while forwarded requests arrive untrusted);
- pass WebSocket upgrades on `/live`, `/ws/*` — the editor is LiveView, and
  collaboration, GraphQL subscriptions and the visual-editing bridge are
  channels;
- send the request `Host` through unchanged — `PHX_HOST` and the origin check
  are validated against it, and multi-tenant sites are resolved from it.

Two symptoms and their usual causes: the browser reports **too many
redirects** on every page → the proxy is not sending `X-Forwarded-Proto`;
the editor loads but every LiveView shows "disconnected" or the page reloads
in a loop → `PHX_HOST` (wrong host, or a scheme baked in) or the proxy not
upgrading WebSockets.

## Backups

Do this before the first real content, not after the first incident.
[`backups.md`](backups.md) is the full runbook — what constitutes a
deployment's state (the database, media if on the Local adapter, and the
environment including `SECRET_KEY_BASE`), the nightly cron using
[`scripts/backup.sh`](../scripts/backup.sh), retention, off-site copy, and the
**restore runbook** from total loss to serving. Three things in it
are worth repeating here:

- **`SECRET_KEY_BASE` is part of the backup.** A database restored under a
  different key boots and serves, but every database-stored key
  (`KilnCMS.Keys.Vault` — the DKIM private key among them) is unrecoverable.
  A new value stops browser session cookies from decrypting, but the sign-in
  tokens and API keys stored in the database are signed or hashed
  independently of it and are not ended, so don't use it to secure a restored
  database: `restore.sh db` ends the access stored in it and holds its staff accounts, which need approving before you
  reopen (see *Restore runbook* in [backups.md](backups.md)).
- **Backups are plaintext until you set a key.** Set `BACKUP_ENCRYPTION_KEY_FILE`
  or `BACKUP_ENCRYPTION_RECIPIENT` and every new one is encrypted when it is
  written, in the app and by `scripts/backup.sh`. The app runs as `nobody`
  (uid 65534), which must be able to read a mounted key file. Keep a copy of the
  key off the server: without it the backups can't be opened
  ([Turn encryption on](backups.md#turn-encryption-on)).
- **The client tools must be at least the server's major version.** `pg_dump`
  refuses a server newer than itself but dumps any older one. The image ships
  `postgresql-client-18`, so it dumps every server up to Postgres 18; the
  in-app Backups page (`/editor/backups`) uses the same tools and the same
  variables (`BACKUP_DIR`, `MEDIA_DIR`, …) as the cron script — two front
  doors to one backup directory. Bump the client pin in the Dockerfile before
  moving to a newer Postgres major: since the
  [backup before migrations](#the-backup-before-migrations), a client older
  than the server stops the boot, not only the Backup button.

In the reference compose stack both doors open on **one host directory**:
Postgres is published on the host loopback (`127.0.0.1:5432`) so the cron in
`backups.md` runs on the host against
`postgres://kiln:…@127.0.0.1:5432/kiln_prod` and writes `/var/backups/kiln`,
and that same directory is bind-mounted into the app at `BACKUP_DIR`, so the
in-app page reads cron's manifest and cron's pruning covers what the page
writes. Cron copies off-site only the files its own run wrote: a backup taken
from the page goes off-site when the app's environment sets
`BACKUP_RCLONE_REMOTE` (the official image ships `rclone`; see
[Backups](backups.md#it-needs-the-client-tools-in-the-image)). One uid has to own that directory and both writers
have to be it — the app runs as `nobody` (uid 65534) and makes its
subdirectories `0700`, so a shared group does not help. Create it **before
the first `up`** (Docker otherwise auto-creates a bind source root-owned; a
later `chown` still fixes it) and run the `backups.md` cron as `nobody` (or
as root) rather than as a third user:

```bash
sudo mkdir -p /var/backups/kiln && sudo chown 65534:65534 /var/backups/kiln
# crontab: 17 3 * * * nobody  DATABASE_URL=… BACKUP_DIR=/var/backups/kiln …/scripts/backup.sh all
```

On any other platform, give `BACKUP_DIR` a persistent mount writable by
`nobody` (the image already owns the default path, so a fresh named volume
mounted there works) or the in-app page will report available and every job
will fail at run time.

**Host cron or an in-app schedule.** Instead of the cron line, a platform
admin can schedule the database and media backups from inside the app:
daily, weekly, every 2 weeks or monthly at a local time, on the **Schedule**
tab of **Backups** (`/editor/backups/schedules`). It needs the
`add_backup_schedules` migration (applied at boot by `bin/migrate`) and the
scheduler job, which is on unless `KILN_BACKUP_SCHEDULER_CRON=false`. Run one
or the other on each component, not both, or every window takes two backups.
Rolling back to a release before the schedules fires none of them, so keep
cron ready if you might roll back
([Schedule backups in the app](backups.md#schedule-backups-in-the-app)).

Five more things the two paths need from a deployment:

- **Keep the host's `scripts/backup.sh` at the release you run.** Cron runs a
  copy outside the image, so an upgrade does not update it. Since v1.9.0 the
  app marks the newest verified backup of each component with a
  `kiln-<stamp>.good` file that `backup.sh prune` must honor, and the script
  splits media into parts as the app does; an older copy ignores both
  ([The last-good marker](backups.md#the-last-good-marker)). Since v1.10.0 the
  app also writes `kiln-<stamp>.hold` for the backups an in-app schedule's
  keep settings hold, which an older copy deletes once they pass
  `BACKUP_KEEP_DAYS` ([The hold markers](backups.md#the-hold-markers)), and a
  live run keeps its `.partial` files fresh, so an older copy's run that is
  quiet for 3 hours can be recorded in History as Interrupted
  ([When a cron run is killed outright](backups.md#when-a-cron-run-is-killed-outright-2478)).
  Since v1.11.0 an in-app backup names its temporary files
  `<name>.<job>-<attempt>.partial`, which an older copy's `prune` neither
  counts nor removes, and the script reads `BACKUP_LOCK_WAIT_SECONDS` and
  `BACKUP_FREE_SPACE_CHECK` as the app does. Since v1.18.0 the script encrypts
  its backups when a `BACKUP_ENCRYPTION_*` variable is on its cron line, and
  needs `age` 1.3 or later on the host for it; an older copy ignores
  the variables and writes plaintext. Copy `scripts/restore.sh` in the
  same rollout. The script needs
  GNU tar or bsdtar on the host, not busybox tar
  ([system-requirements.md](system-requirements.md#running-the-backup-scripts-on-the-host)).
  The reasoning is in [ADR 0041](decisions/0041-the-app-and-backup-sh-agree-on-what-to-keep-only-through-presence-only-marker-files.md) (the markers) and
  [ADR 0042](decisions/0042-backup-sh-re-implements-the-media-planner-in-bash-and-both-change-in-the-same-pull-request.md) (why the script
  splits media itself).
- **The `backup_steps` Oban queue, and one queue per backup directory.**
  In-app backups run as a chain of jobs, one at a time per node, behind a
  cluster-wide lock. A step that must run where the backup's files are runs
  from its backup directory's queue, `backup_dir_<id>`, which each node's
  heartbeat starts at runtime for the directory it reads
  ([Which node runs a step](backups.md#which-node-runs-a-step)). If you size
  `POOL_SIZE` as the sum of queue limits plus web traffic, add two: one for
  each. A deployment that builds Oban's `queues:` list itself must add
  `backup_steps: 1`, or a backup request is accepted and never starts
  ([How an in-app backup runs](backups.md#how-an-in-app-backup-runs-2218));
  the directory queues need no entry. They need Oban's Postgres notifier to
  work: on a database connection that can't `LISTEN`, they never start, and
  backups fall back to the slower routing of earlier releases, with a
  warning in the log.
- **Off-site credentials for `rclone`.** The app runs as `nobody`, which has
  no home directory, so a named remote in `BACKUP_RCLONE_REMOTE` needs
  `RCLONE_CONFIG_<NAME>_*` variables or a mounted `rclone.conf` named by
  `RCLONE_CONFIG` in the app's environment
  ([It needs the client tools in the image](backups.md#it-needs-the-client-tools-in-the-image)).
- **Mounts and hosts for in-app destinations.** A platform admin can add
  more places for in-app backups to go on the **Destinations** tab of
  **Backups**. A **Directory on this server** must be inside one of the
  directories `BACKUP_LOCAL_DESTINATION_ROOTS` lists, and that directory must
  be set and mounted on every node
  ([Let backups be written to a directory on this server](backups.md#let-backups-be-written-to-a-directory-on-this-server)).
  An **S3-compatible storage** endpoint on your own network, or reached over
  `http://`, must be named in `BACKUP_S3_PRIVATE_HOSTS`
  ([Reach a store on your own network](backups.md#reach-a-store-on-your-own-network)).
  An **SFTP server** on your own network must be named in
  `BACKUP_SFTP_PRIVATE_HOSTS`, its own list: `BACKUP_S3_PRIVATE_HOSTS` doesn't
  open a host to SFTP
  ([Reach an SFTP server on your own network](backups.md#reach-an-sftp-server-on-your-own-network)).
  Each node then needs outbound SSH to that server, on port 22 unless the
  destination names another.
  A **WebDAV server** on your own network must be named in
  `BACKUP_WEBDAV_PRIVATE_HOSTS`, again its own list, and is still reached
  over `https://` only, with a certificate the nodes trust
  ([Reach a WebDAV server on your own network](backups.md#reach-a-webdav-server-on-your-own-network)).
  `scripts/backup.sh` never sends to these destinations.
- **A `BACKUP_DIR` that survives a redeploy, for destination retention.**
  Retention on a destination deletes only what this backup directory's
  in-app backups sent there, by the id in `BACKUP_DIR/.kiln-dir-id`. A
  `BACKUP_DIR` that is replaced with the container starts a new id, and the
  backups the earlier one sent are kept from then on, so the destination's
  storage grows. Keep it on a persistent volume, and when you move to a new
  server, carry `.kiln-dir-id` over or adopt the old directory on the
  **Destinations** tab
  ([Adopt another backup directory](backups.md#adopt-another-backup-directory)).

## Optional infrastructure

Nothing beyond Postgres is required. Each of these is opted into by setting
its variables, and the reference compose file starts the matching service
behind a profile so you can enable exactly what you turned on:

| Service | Enable in the app by | Compose profile | Notes |
|---------|----------------------|-----------------|-------|
| **Object storage** (S3, R2, B2, Wasabi, MinIO) | `S3_BUCKET` + `S3_PUBLIC_BASE_URL` + `AWS_ACCESS_KEY_ID`/`AWS_SECRET_ACCESS_KEY`; `S3_ENDPOINT_HOST` for anything non-AWS | `storage` (MinIO) | **Recommended for any Docker deployment.** The Local adapter writes under the release's own `priv/uploads` (`/app/lib/kiln_cms-<version>/priv/uploads` in the image), a path that changes with every version bump, so persisting it across image upgrades means re-mounting a volume per release. Object storage sidesteps that and lets a CDN serve the bytes. [`media-pipeline.md`](media-pipeline.md#production-storage-and-cdn) is the guide; the CDN hostname goes in `CSP_IMG_SRC`. |
| **Meilisearch** (typo-tolerant, faceted search) | `MEILI_URL` (+ `MEILI_MASTER_KEY`, `MEILI_INDEX`) — then backfill the index once from the running release: `bin/kiln_cms rpc 'KilnCMS.Search.Meilisearch.reindex_all()'` (`mix kiln.meili.reindex` is the same thing from a checkout) | `search` | Postgres full-text search is the default and stays available. Run Meilisearch with `MEILI_ENV=production` and a real master key (16+ bytes) — it refuses to start otherwise. [`meilisearch.md`](meilisearch.md). |
| **ClamAV** (malware scanner) | `CLAMAV_HOST=clamav` (or `CLAMAV_SOCKET`) | `antivirus` | Needed for file uploads on public forms ([Take a file on a form](forms.md#take-a-file-on-a-form)): without it no form takes a file, and a form with a required file field is closed. Nothing else uses it. File uploads also need a human-verification provider, since a form takes a file only after a passed check: `CHALLENGE_PROVIDER`, `CHALLENGE_SITE_KEY` and a secret ([Turn on human verification](human-verification.md#turn-on-human-verification)), or a site's own keys. It needs 3 to 4 GB of memory, so the profile is not part of `all`. `clamd` has no password and no encryption, so keep it on a private network and never publish its port. The settings it needs, and why, are in [environment-variables.md](environment-variables.md#malware-scanner-clamav-2263); once it is up, **Malware scanner** on the [Security posture](security-posture.md#malware-scanner) page says so. |
| **Dragonfly / Redis** (shared cache) | Nothing yet — see note | `cache` | Kiln's caches are in-process by decision (D2: minimal ops). **Nothing in the app reads a Redis/Dragonfly URL** — a shared tier-2 cache is a documented intention (`KilnCMS.Firing.Cache`), not a setting you can point at this service. Cross-node cache busts travel over native PubSub: settings, code injection, branding, and since 1.15.0 every content write that changes what is published. They are best effort, and the TTL is the backstop. The profile is kept for parity with the dev compose file; on a single node it does nothing for you. Don't run it expecting a speedup. |

Multi-node itself needs no broker: Phoenix PubSub is native, Oban is
Postgres-backed, and node discovery is `DNS_CLUSTER_QUERY`. Two things a
cluster *does* need: a shared media backend (object storage — Local uploads on
one node are invisible to the others), and **long node names**. The release
ships no `rel/env.sh.eex`, so it starts with `mix release`'s defaults
(`RELEASE_DISTRIBUTION=sname`), and a short-named node cannot connect to the
`kiln_cms@<ip>` names DNSCluster resolves — set `RELEASE_DISTRIBUTION=name`
and `RELEASE_NODE=kiln_cms@<this node's IP>` in each node's environment (the
snippet Phoenix's Fly guide generates), or the nodes stay silently
disconnected and cache busts never cross them. Give every node its own name:
in-app backups key each node's heartbeat by it, and two nodes sharing one can
take a running backup step away from each other
([backups.md](backups.md#several-nodes-and-the-backup-lock)). The reasoning
is in [ADR 0039](decisions/0039-a-backup-steps-node-is-judged-by-a-heartbeat-on-the-database-clock-and-a-superseded-step-is-fenced.md).

The auth budgets need nothing from the cluster at all. The sign-in, second
factor, reset-mail and credential-form budgets count in Postgres
(`throttle_counters`, #1619), so they hold across nodes whether or not the
nodes are connected. Each row is keyed by an HMAC under a key derived from
`SECRET_KEY_BASE` (#3501), so that holds only between nodes that key them
the same way: nodes on two secrets during a rotation, or on v1.13 and a
later release during a rolling deploy, count each client on separate rows
([What zero-downtime does and does not cover](releasing.md#what-zero-downtime-does-and-does-not-cover)).
The flood ceilings (`:api`, `:delivery`, …) stay per node
by design, so an N-node cluster admits N times each of those.

### Several nodes and the breached-password warning

Some warnings that a password is in a known breach show up on a later
request. These include the warning after someone registers or resets a
password, and an administrator's warned sign-in. Until that request arrives,
the warning is held in memory on the node that checked the password, for ten
minutes (`KilnCMS.Accounts.PasswordNotice`). If the sign-in that follows
reaches a different node, the warning isn't shown. A restart loses it too.
The password was accepted either way.

To keep it, turn on **session affinity** (sticky sessions) at your load
balancer, keyed on a cookie, so one browser keeps reaching the same node.
Without affinity, the `[:kiln_cms, :password, :breach_check]` telemetry
event is the record of what was found
([observability](observability.md#breached-password-checks)). Nothing else
in Kiln needs affinity.

The note is kept out of Postgres on purpose. Stored there, "this account's
password is in a breach" would end up in backups, staging copies and exports.
A node-local entry that expires in ten minutes leaves no such trail. See the
[threat model](threat-model.md#breached-passwords).

## The reference `docker-compose.prod.yml`

[`docker-compose.prod.yml`](../docker-compose.prod.yml) runs the app and a
pgvector Postgres, with MinIO, Meilisearch and Dragonfly behind the profiles
above. It is a starting point, not a platform: it does not terminate TLS,
does not schedule backups (it only makes them possible: host cron or an
in-app schedule takes them, above), and keeps
Postgres on the compose network with TLS off because the traffic never leaves
the host. It needs the Docker Compose v2 plugin (2.24 or newer — older
releases evaluate the nested default that lets `DATABASE_URL` replace the
bundled Postgres eagerly); the project is namespaced `kiln-prod` so it never
shares volumes with the dev `docker-compose.yml` on the same machine (they
do share the default published ports 5432/9000/9001 — set `POSTGRES_PORT` /
`MINIO_PORT` if both stacks are up).

```bash
# .env.prod (at the repo root): SECRET_KEY_BASE, TOKEN_SIGNING_SECRET, PHX_HOST,
# POSTGRES_PASSWORD (URL-safe: `openssl rand -hex 32`), TRUSTED_PROXIES, plus
# any optional variable from environment-variables.md
docker compose -f docker-compose.prod.yml --env-file .env.prod up -d
docker compose -f docker-compose.prod.yml --env-file .env.prod --profile storage up -d   # + MinIO
docker compose -f docker-compose.prod.yml --env-file .env.prod logs -f app
```

Configuration is one file, `.env.prod`, used two ways: `--env-file`
interpolates the compose file (image tag, ports, the required secrets — it
**fails fast**, naming the variable, if `SECRET_KEY_BASE`,
`TOKEN_SIGNING_SECRET`, `PHX_HOST` or `POSTGRES_PASSWORD` are unset), and the
app service loads the same file as its `env_file`, so any optional variable
you add there reaches the container. **The compose file's header is the
contract for that file** — how Compose parses it (`$` expands; `$$` or single
quotes for a literal), that it must sit at the repository root or
`KILN_ENV_FILE` must name it, why optional variables are passed through rather
than listed with empty defaults (several are presence-checked: `S3_BUCKET=`
would switch the storage adapter to S3 with no bucket), and every variable
the file itself reads. Two of its points matter before you write the file:

- **`POSTGRES_PASSWORD` is spliced into `DATABASE_URL`**, so it must be
  URL-safe — `openssl rand -hex 32`. Base64 output (`mix phx.gen.secret`,
  `openssl rand -base64`) contains `/` more often than not, and `/ # ? %`
  break or silently corrupt the URL while Postgres itself accepts them.
- **An external or managed Postgres** is `DATABASE_URL=… DATABASE_SSL=true`
  in `.env.prod` (plus `DATABASE_SSL_CACERTFILE` if you have the CA) — like
  everything under `environment:` except `PHX_SERVER`, they take your
  `.env.prod` value ahead of the bundled default. Then **delete the
  `postgres` service and the app's `depends_on`**
  from the compose file: left in, it starts with no password, restart-loops,
  and every later plain `up -d` (upgrades included) fails on the dependency.

Every *app* variable in that header is a row in
[`environment-variables.md`](environment-variables.md); the header marks the
handful the compose file alone reads (`KILN_IMAGE`, `KILN_ENV_FILE`,
`BACKUP_HOST_DIR`, the `*_PORT` publish ports), which are not.

Put a proxy on the same host in front of `127.0.0.1:4000` — the app is
published on loopback only, on purpose. Caddy is the least configuration:

```caddyfile
cms.example.com {
    reverse_proxy 127.0.0.1:4000
}
```

Caddy sends `X-Forwarded-For` and `X-Forwarded-Proto` and upgrades WebSockets
by default; then set `TRUSTED_PROXIES` to the compose network's range
(`docker network inspect kiln-prod_default` shows it — the host's loopback
connections arrive from that bridge). It must be listed although it is private.
Docker may give the network another range when it is re-created, so check it
again after a `docker compose down`, or fix the subnet in the compose file. Do **not**
re-publish the app on `0.0.0.0` to reach it from a proxy on another machine:
a Docker-published port bypasses the host firewall, and Docker can hand on
its connections from the bridge's own address, which `TRUSTED_PROXIES` lists,
so the app would honour `X-Forwarded-For` from whoever reaches it — bind a private interface instead, or run the proxy inside the compose
network.

## Platform notes

**Coolify (the project's own production).** Production for this repository is
a single VPS running Coolify, deploying by a manual **Redeploy** that builds
the Dockerfile and starts the container: migrations run on boot, assets build
at image build, and the health check is `/live`. Everything above applies as
is; environment goes in Coolify's application settings (turn on **Include
Source Commit in Build** so the image records its commit — see
[Building the image](#building-the-image)), and Coolify's Traefik
is the proxy — set `TRUSTED_PROXIES` to its docker network range
(`docker network inspect coolify` shows it; often `10.0.x.0/24`), and add your
CDN's ranges if one is in front. The
per-release checklists under *Audits & release checklists* were written
against this target and describe, per feature batch, what to verify after a
Redeploy — nothing there changes how to deploy.

**Kubernetes / any orchestrator.** Liveness probe `/live`, readiness probe
`/up`, and a **`startupProbe`** on `/live` with a generous
`failureThreshold × periodSeconds` (minutes, not seconds) rather than a fixed
`initialDelaySeconds`: `/live` only answers once `bin/migrate` has finished,
so a long data-rewriting migration, or the
[database backup taken before it](#the-backup-before-migrations), under a
60-second liveness window gets the pod killed mid-migration and never
converges. With `readOnlyRootFilesystem: true`, mount a writable volume at
`BACKUP_DIR`, or that backup fails and the pod does not start. Several replicas may start
together; the migration lock handles it. Use object storage for media, and
long node names for clustering (above).

**Render / Railway / Fly.io / DigitalOcean — one-click.** Render, Fly.io and
DigitalOcean have a template in the repository, and Railway a recipe, that run
the published image with a database and persistent media: see
[deploy-platforms.md](deploy-platforms.md).

**Other Dockerfile PaaS.** Build from the Dockerfile; set
the required variables as secrets; internal port `PORT` (4000); health check
path `/up` for routing (the platform is the load balancer here) — and if the
platform *restarts* on health failure, `/live`. `fly ssh console` gets you a
shell for the first-admin `bin/kiln_cms remote`.

## Production hardening checklist

The
[README's checklist](https://github.com/The-Verscienta/kiln_cms/blob/main/README.md#production-hardening-checklist)
is the canonical list; in deploy order:

- `dev_routes` off — it is; a `:prod` release refuses to boot otherwise.
- Database TLS on (default), with `DATABASE_SSL_CACERTFILE` when the provider
  publishes a CA bundle.
- `TRUSTED_PROXIES` lists every hop behind a proxy, and
  `TRUSTED_PROXY_HEADER` names the header it writes if that isn't
  `X-Forwarded-For` ([check it](deploy-platforms.md#checking-what-kiln-sees)).
  With no proxy, load balancer or CDN in front, it is `none`.
- If the console should only be reachable from your own networks, a site
  admin turns on the [admin allowlist](admin-allowlist.md); know how to
  [recover from a lock-out](admin-allowlist.md#recovering-from-a-lock-out)
  before they do.
- `PHX_HOST` correct; `CHECK_ORIGINS` for any additional hostnames.
- `CORS_ORIGINS` unset unless a separate front end reads the headless API —
  the write API and the visual-editing bridge are inert cross-origin until it
  is set ([`deploy-write-visual-editing.md`](deploy-write-visual-editing.md)
  is the checklist for turning that on).
- Registration closed once the first admin exists, unless the site is meant
  to be open — `config :kiln_cms, :registration_enabled, false` is compile-time
  config, so this is a rebuild, not an env change. Bring people in afterwards
  by [inviting them from Team](account-administration.md#invite-someone-to-a-site);
  invitations are mailed, so outgoing mail must work first. A site admin can
  also close one site without a rebuild, on **Registrations**
  ([Close registration on a site](account-administration.md#close-registration-on-a-site));
  that covers their site only and is not a substitute for this.
- Backups scheduled and a restore rehearsed ([`backups.md`](backups.md#restore-drill-quarterly)),
  and encrypted if they leave the server
  ([Encrypting backups](backups.md#encrypting-backups)).
- Error tracking / tracing (`SENTRY_DSN`, OpenTelemetry) — env-gated no-ops
  until set ([`observability.md`](observability.md)).
- Sensitive files kept out of public storage — see the warning below.

### Public media is readable by anyone with its URL

> **Warning.** Every public media file — every image, and every document or
> A/V file that is not gated to an audience — is served with **no
> authentication** at `/uploads/<key>` (Local adapter, `Plug.Static`) or at
> `S3_PUBLIC_BASE_URL` + `<key>` (S3 and its CDN). Being unpublished, or
> unlinked, does not hide it.

The keys are random UUIDs, so such a URL can't be guessed — it works as a
capability, and whoever holds it can read the file. For anything that must
stay private: set `S3_PRIVATE_BUCKET` if you run the S3 adapter (the Local
adapter's private directory needs nothing), then give the document or A/V
item a non-public audience, which moves it to private storage served only
through the authorized download and stream routes. Images can't be gated,
so don't upload sensitive ones. On S3, don't let the public bucket be
listed. The full explanation, and what gating can't undo, is in
[`media-pipeline.md`](media-pipeline.md#public-media-urls-are-capability-urls);
the threat-model entry is *Media (`/uploads/*`)* in
[`threat-model.md`](threat-model.md).

## Jobs interrupted by a deploy

Stopping a node (`SIGTERM`, a rolling deploy, a scale-down) gives its running
Oban jobs 15 s (`shutdown_grace_period`) to finish. A job still running after
that is killed, and its row is left in `executing` with nobody working it.

Kiln runs `Oban.Lifeline` to recover these. Once a minute the cluster's Oban
leader looks for jobs that have been `executing` for longer than
**`KILN_OBAN_RESCUE_AFTER_MINUTES`** (default **180**). It moves each back to
`available` to run again, or to `discarded` if it had already used its last
attempt. Without the rescue, such a row would stay `executing` for ever. For a
`unique` worker it would also block every later enqueue of the same job.

The rescue goes by time alone. It cannot tell a dead job from a slow one, so
the window must be longer than any job legitimately runs. Otherwise a live job
runs a second time. The longest job with a timeout is a backup step
(`KilnCMS.Backups.StepWorker`, 2 h), and a test fails if any worker's `timeout/1`
comes within 30 minutes of the window. Raise the variable if you have added a
longer worker. Lower it to get stranded work back sooner, but only if you know
your longest real job. `false` switches the rescue off, for a deployment that
runs its own rescuer (a Lifeline already in the Oban plugin list is left
alone).

A rescued job starts again from the beginning. What that means for each kind
of work:

- **Idempotent, safe to repeat:** firing and re-firing (artifacts upsert),
  search indexing and embeddings, media variants and the A/V metadata strip,
  CDN purges, scheduled publish/unpublish triggers, cron sweeps, billing
  webhooks (claimed once per event). The occurrence backfill is safe to repeat
  too, but it has a single attempt: a rescued run is discarded, not restarted,
  and the next boot queues it again.
- **Delivered at least once:** outbound webhooks, federation deliveries, web
  push, and single emails (transactional mail, form notifications, one
  newsletter recipient). A job killed after the remote side accepted the
  message but before Oban recorded success sends it again. This is the same
  guarantee an ordinary retry already gives.
- **Newsletter fan-out** (`SendWorker`) is safe to repeat. Each
  `{send, subscriber}` pair can be enqueued only once, so a repeat reaches only
  the recipients the first run missed.
- **Backups do not wait for the rescue.** A backup step on a stopped node is
  taken back by the backup heartbeat of any node within about 3 minutes (or
  at the restarted node's first beat), and requeued under the same stamp with
  the attempts it had left, reusing the files already finished
  ([backups.md](backups.md#several-nodes-and-the-backup-lock)). Its job is
  canceled first, so Lifeline never re-runs it. The reasoning is in
  [ADR 0039](decisions/0039-a-backup-steps-node-is-judged-by-a-heartbeat-on-the-database-clock-and-a-superseded-step-is-fenced.md).
- **Form mail and automation jobs keep their args when discarded this way.**
  A job that finishes normally drops the submitted form data or the
  automation payload from its row; one Lifeline discards ran none of its
  code, so it keeps them until `KilnCMS.Jobs.PrivateArgsScrub` next runs
  (daily, and ten minutes after each boot;
  [Job args retention](data-flows.md#job-args-retention)).
- **`max_attempts: 1` workers are discarded, not re-run:** demo reset, slug
  regeneration, content-release go-live/rollback. A release left in
  `publishing` or `rolling_back` is freed with the admin-only **abandon**
  action in the release console.

## Verifying the published image

Each image published to `ghcr.io/the-verscienta/kiln_cms` from v1.19.0 on
carries a signed statement of where it was built
([#3909](https://github.com/The-Verscienta/kiln_cms/issues/3909)). Earlier
images have none, and the command below fails for them.

With the [GitHub CLI](https://cli.github.com/), for version `X.Y.Z`:

```bash
gh attestation verify oci://ghcr.io/the-verscienta/kiln_cms:X.Y.Z \
  --repo The-Verscienta/kiln_cms \
  --signer-workflow The-Verscienta/kiln_cms/.github/workflows/release.yml \
  --source-ref refs/tags/vX.Y.Z \
  --deny-self-hosted-runners
```

Exit 0 means the image's digest was built by this repository's release
workflow, from the tag `vX.Y.Z`, on a GitHub-hosted runner. Each flag
matters:

- `--signer-workflow` refuses a statement made by any other workflow in the
  repository.
- `--source-ref` refuses an image built from another tag or from a branch,
  so a registry tag `X.Y.Z` that was moved to another release's image fails.
- Without `--deny-self-hosted-runners` a runner someone else controls would
  pass.

The command resolves the tag to a digest and verifies the digest. To run
exactly what you verified, deploy by that digest
(`ghcr.io/the-verscienta/kiln_cms@sha256:…`), which the release run prints
in its summary, and not by the tag.

What this does not tell you:

- **That the release was approved.** The publishing job runs in a `release`
  environment that needs a maintainer's approval, and the signing certificate
  records the environment's name, but `gh attestation verify` has no flag
  that requires it.
- **What is in the image.** There is no signed list of its packages and no
  vulnerability scan yet; both are the rest of #3909.
- **Anything about an image you built yourself**, including one built from
  this repository with a `PROJECT` overlay or `KILN_ML=1`.

A fork verifies against its own repository and workflow path.

From v1.19.0 on the image carries a second statement, the
release manifest, which says whether the release is a security fix and
what an updater may do with it. Add `--predicate-type
https://kilncms.dev/attestations/release-manifest/v1` to the command to
verify and read it ([The release manifest](releasing.md#the-release-manifest)).
A release the maintainers withdrew carries a third, with the predicate type
`https://kilncms.dev/attestations/release-withdrawal/v1`
([Withdrawing a release](releasing.md#withdrawing-a-release)).

Why this exists, and what will read it: [ADR 0121](decisions/0121-a-running-kiln-only-asks-for-an-upgrade-and-an-updater-outside-it-verifies-the-signed-release-and-swaps-the-image.md).

## Upgrading a deployment

For a running instance an upgrade is: read the release's `### Upgrade notes`,
`### Breaking` and `### Known issues` sections in [`CHANGELOG.md`](../CHANGELOG.md), rebuild or pull the new image,
restart (on the reference stack, `docker compose -f docker-compose.prod.yml
--env-file .env.prod up -d`). Migrations run on boot, after a database backup
([above](#the-backup-before-migrations)); nothing else is automatic, and the changelog
sections are where a release says if it needs more (a new required variable, a
reindex, a backfill). Downstream projects that pin Kiln as a submodule move
the pin with `mix kiln.update`, which prints those sections before it does —
[`releasing.md`](releasing.md#updating-a-project-to-a-release).

**Finding out about a release.** **Operations → System** (`/editor/system`,
platform admins) shows "Update available" with the newer version when an
admin opens it. A red **Security fix** badge beside it means that the
release list on kilncms.dev marks that release as a security fix, and
**Includes security fixes** that an earlier release you have not taken was
one. The badge doesn't say that your installation is affected: the
**Security notices** line on the same page does
([Check whether a notice covers your Kiln](security-posture.md#security-notices-for-kiln)).
Kiln doesn't upgrade itself, and the page has no button for it.

**Copies of the scripts kept on a host.** A new image doesn't update a
copy of `scripts/backup.sh` or `scripts/restore.sh` kept on a host for cron
or for restores. Replace each with the release's copy when you upgrade. A
current `restore.sh` run with no arguments prints a usage line that names
`end-access`; it ends the stored access in the database it restores and
holds its staff accounts. `restore.sh db` and `end-access` now refuse to run
without `RESTORE_KEEP_ADMIN=<an admin's email>` (or `RESTORE_KEEP_ACCOUNTS=1`
for a routine restore), so update any script that calls them. Success is
exit 0 plus the line
`KILN_RESTORE_ACCESS_STATUS=ended-held-and-checked`, or
`KILN_RESTORE_ACCESS_STATUS=ended-and-checked-accounts-kept` when nothing was
held; the earlier `ended-and-checked` is no longer printed
([restore runbook](backups.md#exit-codes-and-the-status-line)). A copy
from v1.14.1 or earlier also runs `createdb` against libpq's default server
rather than the one `RESTORE_DATABASE_URL` names
([#3329](https://github.com/The-Verscienta/kiln_cms/issues/3329)).

**Never serve a held database with v1.14.1 or earlier.** On those releases
a held account's password and passkeys don't work, since the hold replaced
the one and deleted the others, but its sign-in links and single sign-on do,
so they would let held accounts back in. To roll back to such
a release around a restore, restore with `RESTORE_KEEP_ACCOUNTS=1`, which
holds nobody
([Rolling back after a database restore](releasing.md#rolling-back-after-a-database-restore)).

**Your own Oban `queues:` list.** A deployment that builds Oban's `queues:`
itself rather than keeping `config/config.exs`'s must add each queue a
release introduces, or that queue's jobs are accepted and never run. Seven
are easy to miss because nothing visible waits on them:

- `backup_steps: 1` (1.9): every in-app backup step. Without it a backup
  request is accepted and never starts.
- `occurrence_backfill: 1`: the boot-time recompute of events' next dates
  ([Events](events.md#recomputing-stored-dates-at-boot)). Without it a release
  that changes how recurrence rules expand keeps listing events by the old
  dates.
- `billing_sweeper: 1`: the billing webhook sweeper, every ten minutes
  ([Memberships](memberships.md#the-webhook-sweeper)). Without it a payment event
  that was acknowledged and never processed stays that way, with no log line.
- `billing_maintenance: 1`: billing's scheduled upkeep, the daily purge of
  recorded provider webhook events and the hourly membership reconcile
  ([Memberships](memberships.md#reconciling-memberships-with-the-provider)).
  Without it recorded events, with customer emails and names, are kept forever
  and a membership whose cancellation was lost keeps granting access, or one
  whose payment event was lost keeps granting none.
- `backup_operations: 3`: the editor operations that back up first, **Empty
  trash** and deleting a form that has submissions
  ([Backups before risky operations](backups.md#backups-before-risky-operations-2228)).
  Without it those operations are accepted and never run. Each job holds its slot while it waits for its backup,
  up to 2 hours (its timeout is 150 minutes), so the queue stays narrow.
- `readback: 3` (1.18): the read-back checks (**Webhooks → Page checks**), which
  look at a consumer's page after its webhook is acknowledged, and the sweep
  that picks up lost ones. Without it no page is ever looked at. Add it even if no read-back target is approved:
  the sweep is queued every ten minutes on every install, and those jobs would
  pile up.
- `media_maintenance: 1`: the hourly sweep that asks again for the poster,
  duration or variants of media whose processing met a storage outage
  ([Media pipeline](media-pipeline.md#after-a-storage-outage)), and the hourly
  reaper that removes [held uploads that can't be
  stripped](media-pipeline.md#a-held-upload-whose-strip-ran-out-of-attempts).
  Also the job that deletes the files of deleted form entries: without the
  queue those files are never deleted.
  Without it their jobs wait for ever, and such an item stays without them until
  you [ask by hand](media-pipeline.md#process-media-again-by-hand).

`backup_operations` and `readback` are concurrency 3 and the rest 1; if you size
`POOL_SIZE` as the sum of queue limits plus web traffic, add that many. The per-directory backup queues,
`backup_dir_<id>`, are started at runtime and need no entry (add one more
connection for the one each node runs;
[Which node runs a step](backups.md#which-node-runs-a-step)). A plugin that already declares a queue of the
same name turns `mix kiln.plugins.doctor` red
([overlay-contract.md](overlay-contract.md)).

**Media processed during a storage outage before the upgrade.** The upgrade
that adds the `media_maintenance` queue (#3295) starts recording which media
items still need their poster, duration or variants. Items from before it have
no such record, so the hourly sweep skips them. If storage was ever
unavailable while files were being uploaded, run
`mix kiln.media.reprocess_av` (audio and video) and
`mix kiln.media.regenerate_variants` (images) once every node runs the new
release. The commands for a release, and for several sites, are in
[Process media again by hand](media-pipeline.md#process-media-again-by-hand).

**Reporting access.** BI tools read published content through the
`kiln_reporting_v1` views with a read-only role that
`mix kiln.reporting.sql` prints. Re-run its grants after an upgrade that adds
views, and point the tool at a read replica. See
[`reporting.md`](reporting.md).
