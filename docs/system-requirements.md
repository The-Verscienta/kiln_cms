# Minimum system requirements

What a machine needs to run Kiln, to build the release image, and to develop
on it. Written against v1.18.0. The versions here restate
[`.tool-versions`](https://github.com/The-Verscienta/kiln_cms/blob/main/.tool-versions)
and the [`Dockerfile`](https://github.com/The-Verscienta/kiln_cms/blob/main/Dockerfile);
when they disagree, those files win and this page needs editing
(`mix kiln.toolchain.check` fails when the two of them drift from each other).

## Running the release image

The prebuilt image (`ghcr.io/the-verscienta/kiln_cms`, one per version tag)
carries the release and every native library it needs. A deployment adds
Postgres, a reverse proxy, and somewhere for media to live.

| | Minimum | Recommended | Notes |
|---|---|---|---|
| CPU | 1 shared vCPU | 2 vCPU | The BEAM uses every core it is given; one is enough for a small site. The Fly and DigitalOcean specs use one; the Render blueprint's `0.5c-512mb` plan gives it half of one |
| RAM | 512 MB | 1 GB | 512 MB runs a small site (the Render blueprint's `0.5c-512mb` plan); the Fly and DigitalOcean specs use 1 GB. Image processing (libvips) and in-app backups are the spikes |
| Disk | Image plus media | A volume or object storage for media | Uploads live on the container's local disk unless `KILN_MEDIA_ROOT` points at a mounted volume or `S3_BUCKET` is set; a redeploy discards the local disk. The Render blueprint mounts 1 GB at `/app/media`. A boot with a migration pending also writes a database dump to `BACKUP_DIR` (default `/var/backups/kiln`) and stops if it can't, so give that directory room for one dump (two with [backup encryption](backups.md#before-you-turn-encryption-on) on), on a volume if the backup should survive a restart ([deploy.md](deploy.md#the-backup-before-migrations)) |
| Postgres | 17 with the `vector` extension | 17, `pgvector/pgvector:pg17` | The only required service. CI runs the test suite on 16 (`pgvector/pgvector:pg16`) and the compose files run 17; no other major is tested. The image's `pg_dump` must be at least the server's major version, and it is 18. Extensions created on migrate: `citext`, `pg_trgm`, `unaccent`, `vector`; a server without `vector` available fails at `mix ash.setup` with "extension vector is not available" |
| Postgres pool | `POOL_SIZE=10` (the default) | `POOL_SIZE=25` to start, then tune by "Oban queues & pool sizing" in [performance.md](performance.md) | The pool is shared by web requests and Oban workers, whose configured queues add up to 60 concurrent jobs (each backup directory's own queue adds one more), so a busy instance wants more than the default. Each node opens its own pool: the Postgres server's `max_connections` must cover `POOL_SIZE` × nodes, plus backups and anything else connecting |
| Reverse proxy | TLS termination, WebSocket pass-through | | LiveView and the API sockets need WebSockets forwarded; the proxy must set `x-forwarded-proto`, and `x-forwarded-for` or the header you name in `TRUSTED_PROXY_HEADER`. List every proxy in `TRUSTED_PROXIES`. See [deploy.md](deploy.md) |
| Main host reachable | The `PHX_HOST` address answers everyone who signs in | | Passkeys and the authenticator app are added and removed only on the main host or a console host (`KILN_CONSOLE_HOST`). A site that requires two-step sign-in sends a person who has no second factor yet to `/account/two-factor` there, so on a multi-site install the main host must be reachable by every site's members, readers included when a site requires it of everyone. See [Requiring two-step sign-in on a site](two-factor-auth.md#requiring-two-step-sign-in-on-a-site) |
| Outbound network | 443, and DNS | | Webhooks, oEmbed, the update feed, the search engines' published crawler IP lists, image imports and the CDN purge all go out over HTTPS through `KilnCMS.SafeFetch`. Some calls are on by default; see [Outbound calls made by default](#outbound-calls-made-by-default) below for each, and the switch that stops it. Port 25 outbound only for `MAIL_MODE=direct` (the built-in MTA); most clouds block it, see [direct-email-delivery.md](direct-email-delivery.md) |
| Database TLS | On by default | | `ssl: true`; set `DATABASE_SSL_CACERTFILE` to verify the server certificate. In-app backups and demo resets give `pg_dump` and `psql` the same TLS settings ([backups.md](backups.md#how-the-backup-tools-choose-tls-2830)). A database URL with `sslpassword` (an encrypted client key's passphrase) is refused by every backup and restore tool: use a client key that is not encrypted |

**Native libraries in the runner.** These are installed in the image and are
what a from-source deployment has to provide itself:

| Library | Used for | If missing |
|---|---|---|
| libvips 8.13 or later (`vix` bundles 8.18; `libvips42t64` on Debian trixie) | Every image derivative and transform | Uploads fail to derive; nothing else runs. Older than 8.13: the app refuses to boot, since it cannot block libvips' untrusted loaders |
| `qpdf` | PDF metadata stripping on upload | A PDF that cannot be stripped is **refused** (a privacy control that silently does not apply is worse than none), see [media-pipeline.md](media-pipeline.md). Without a `qpdf` of 11.10 or newer, public forms also take no files of any type ([forms.md](forms.md#when-the-site-cannot-take-files)) |
| `postgresql-client-18` (`pg_dump`) | In-app backups, and the pre-migrate backup at boot | Backups unavailable, and a boot with a migration pending is stopped. **Must be at least the server's major version**; see [backups.md](backups.md) |
| `rclone` (a pinned upstream release, checksum-verified at build time) | The off-site copy of in-app backups to `BACKUP_RCLONE_REMOTE` and to **Rclone remote** destinations | With `BACKUP_RCLONE_REMOTE` set, every in-app backup's copy there fails, and the Backups page says so beforehand; an Rclone remote destination can't be saved. **Directory on this server** and **S3-compatible storage** destinations don't use it. See [backups.md](backups.md#it-needs-the-client-tools-in-the-image) |
| `ffmpeg` | A/V duration, poster frames, A/V metadata stripping | Optional and not in the image. Without it audio and video upload without enrichment (after installing it, [run `mix kiln.media.reprocess_av`](media-pipeline.md#process-media-again-by-hand)), and `REQUIRE_AV_METADATA_STRIP` turns a missing strip into a refusal |
| `openssl`, `ca-certificates`, `locales` (`en_US.UTF-8`) | TLS, outbound HTTPS, the BEAM's string handling | Boot failures. OpenSSL 3.5 or later (trixie's), at build and at run time, for post-quantum key exchange ([security-posture.md](security-posture.md#post-quantum-key-exchange)); older, connections fall back to classical key exchange, and a set `BACKUP_ENCRYPTION_KEY` or `BACKUP_ENCRYPTION_RECIPIENT` stops the boot ([backups.md](backups.md#encrypting-backups)) |

**Optional services.** None are required, and the dev and prod compose files
keep each behind a profile:

| Service | Profile | What it adds |
|---|---|---|
| S3-compatible object storage (MinIO in compose) | `storage` | Media that survives redeploys and serves from a CDN. Any S3 API works. A large upload's default pace, `S3_UPLOAD_MIN_BYTES_PER_SECOND`, suits an uplink of about 1 Mbit/s or more; lower it on a slower one ([environment-variables.md](environment-variables.md)). It also sets how long a deferred audio or video metadata strip may run, up to 2 hours, so a 500 MB video needs about 1.1 Mbit/s ([media-pipeline.md](media-pipeline.md#large-objects)) |
| Meilisearch v1.11 | `search` | An alternative search backend; Postgres full-text is the default and is what search is tuned on |
| ClamAV (`clamd`) | `antivirus` | Malware scanning, for file uploads on public forms ([Take a file on a form](forms.md#take-a-file-on-a-form)). Without it no form takes a file; nothing else uses it. A form also takes a file only after a passed human check, so file uploads need a [human-verification](human-verification.md#turn-on-human-verification) provider as well, which is an outside service and not a Compose profile. Give it 3 to 4 GB of memory of its own, which is more than Kiln itself needs: it holds every signature in memory, and twice that while it reloads them. The profile is not part of `all`. It needs outbound HTTPS to ClamAV's servers for its signatures ([environment-variables.md](environment-variables.md#malware-scanner-clamav-2263)) |
| Dragonfly / Redis | `cache` | Nothing today: Kiln's caches are in-process by decision (D2) and cross-node busts travel over native PubSub. Kept for parity only |

**Multi-node** needs no broker: PubSub is native, Oban is Postgres-backed,
and node discovery is `DNS_CLUSTER_QUERY`. It does need long node names
(`RELEASE_NODE=kiln_cms@<ip>`) and a shared media store; see
[deploy.md](deploy.md).

**The ML stack is not in the default image.** Semantic search and the
reranker need a `KILN_ML=1` build with Bumblebee, Nx and EXLA; that build is
larger; the plan does not yet size it, so budget RAM for the model separately.
A default build runs keyword search and reports `KilnCMS.Search.ML.available?/0`
as false.

### Outbound calls made by default

A fresh deployment that sets no optional variable still makes these requests.
A firewall that allows only listed hosts must allow them, or each feature
degrades as described; each has a switch for a deployment that must make no
such call.

| Call | Destination | When | Switch it off with |
|---|---|---|---|
| Breached-password check | `api.pwnedpasswords.com:443` (the first five characters of the password's SHA-1 only) | When someone sets a password, and when an administrator signs in on a site that checks at sign-in | `BREACHED_PASSWORD_CHECK=false`. Blocked, the check gives up and the password is accepted ([environment-variables.md](environment-variables.md#breached-password-check-2240)) |
| Search-engine crawler verification | The node's DNS resolvers (`/etc/resolv.conf`): PTR, A and AAAA lookups | When a request claims to be Googlebot, bingbot or another search engine; with the smart 404 guard on, also at most one PTR lookup a minute for `8.8.8.8` while lookups go unanswered | `KILN_CRAWLER_VERIFICATION=false`. Without DNS, claims stay unverified and are held to the browser rate ([bot-budgets.md](bot-budgets.md#verified-search-engines)) |
| Search engines' published crawler IP lists | `developers.google.com:443`, `www.bing.com:443`, `search.developer.apple.com:443` and `duckduckgo.com:443`: one fixed JSON file each, nothing about the instance sent | **On a schedule**, the only default call that is: every 6 hours from one node (`KILN_CRAWLER_RANGES_CRON`, `17 */6 * * *`), plus about 20 seconds after a node starts and every 10 minutes while a list is missing or stale (at most one fetch per 10 minutes across the cluster). Any node may fetch, so allow all of them | `KILN_CRAWLER_RANGES=false` (or `KILN_CRAWLER_VERIFICATION=false`). Blocked, a warning is logged per engine and claims are checked by DNS alone, as before ([bot-budgets.md](bot-budgets.md#published-ip-ranges)) |
| Update check and core security notices | `kilncms.dev:443`, and the GitHub releases API only when kilncms.dev fails | When an admin opens System (`/editor/system`), or a platform admin opens Security posture with no answer cached; never on a schedule ([environment-variables.md](environment-variables.md#upstream-update-check)) | `KILN_UPDATE_CHECK=false` |
| Plugin health check | `hex.pm:443` (each Hex plugin's name and version) and the security notices feed | When a platform admin opens System, or Security posture with nothing cached, selects **Check plugins now**, or calls `POST /api/security/plugin-health/check` (those two at most once a minute per node, together); only for plugins from Hex, git or a path | `KILN_PLUGIN_HEALTH_CHECK=false`, or `KILN_UPDATE_CHECK=false` ([environment-variables.md](environment-variables.md#plugin-health-check-2244)) |

Opt-in calls, made only once you configure the feature: human verification
(a site admin can also set it up for their own forms, unless
`CHALLENGE_FORMS=false`, see
[A site's own keys](human-verification.md#a-sites-own-keys);
`challenges.cloudflare.com` for Turnstile, `www.recaptcha.net` for reCAPTCHA,
from the server and from visitors' browsers; each node must resolve that host
to a public address: since v1.13.1 a failed lookup no longer counts as the
provider being down, so sign-ins and registrations that need a check are
refused and form submissions held, see
[Check that each node can look up its provider](human-verification.md#check-that-each-node-can-look-up-its-provider)), the `BACKUP_RCLONE_REMOTE`
remote and every [backup destination](backups.md#send-backups-to-several-destinations)
(Kiln calls an S3-compatible store itself, not through rclone, and an SFTP
server over SSH, on port 22 unless the destination names another, and a WebDAV server over HTTPS, on port 443 unless its URL names another; a destination on a private or LAN address must be listed in `BACKUP_S3_PRIVATE_HOSTS`, `BACKUP_SFTP_PRIVATE_HOSTS` or `BACKUP_WEBDAV_PRIVATE_HOSTS`, see [Reach a store on your own network](backups.md#reach-a-store-on-your-own-network), [Reach an SFTP server on your own network](backups.md#reach-an-sftp-server-on-your-own-network) and [Reach a WebDAV server on your own network](backups.md#reach-a-webdav-server-on-your-own-network)),
`KILN_CDN_PURGE_URL`, webhooks (a Slack-format endpoint posts to the chat
tool's incoming-webhook URL, such as `hooks.slack.com`),
[page checks](webhooks.md#check-that-the-page-really-changed) (Kiln requests the
page addresses an admin approved, over HTTPS on port 443), a site's app icon
that is on another host (fetched when someone saves `/editor/branding` and again
every night at 04:50 UTC), mail, S3,
Meilisearch, Sentry, OpenTelemetry, and the AI providers.

## Presets

Three environment files under
[`deploy/presets/`](https://github.com/The-Verscienta/kiln_cms/tree/main/deploy/presets)
turn the runtime features on or off as a set. Each layers on `.env.prod`,
which keeps the required variables and the secrets; a preset holds neither.

| Preset | Image | What is on | Needs from the host |
|---|---|---|---|
| `minimal.env` | `kiln_cms:1.x` | Console, delivery, backups, media on a volume. No optional integration calls out and no mail leaves; the [default calls](#outbound-calls-made-by-default) still run unless you add their switches | 512 MB, Postgres, a volume at `/app/media` |
| `publishing.env` | `kiln_cms:1.x` | Mail over SMTP, oEmbed cards, provenance signing, CDN purge hooks, error tracking | 1 GB, Postgres, an SMTP relay, outbound 443; optionally S3 and a CDN |
| `everything.env` | `kiln_cms:1.x-ml` | `publishing` plus Meilisearch, federation, experiments, the metrics listener, the LLM assistants and reranking | 2 GB, Postgres, SMTP, S3, Meilisearch, an LLM provider key |

The only thing an image decides is whether the ML stack is compiled in
(`KILN_ML`); every other optional subsystem is in every image and the preset
switches it. The `-ml` tag is [#1932](https://github.com/The-Verscienta/kiln_cms/issues/1932);
until it ships, `everything.env` runs on the lean image with reranking and
semantic search off.

```bash
docker compose -f docker-compose.prod.yml \
  --env-file .env.prod --env-file deploy/presets/publishing.env up -d
```

## Building the release image

A `docker build` on a laptop, a CI job, or a PaaS that builds from the
Dockerfile (Coolify, Render) all do the same thing.

| | Minimum | Recommended | Notes |
|---|---|---|---|
| RAM | 2 GB (marginal) | 4 GB | Peak is `mix deps.compile`, not the app: the Ash ecosystem compiles in one BEAM. The Dockerfile caps the build BEAM to two schedulers so a small host is not OOM-killed |
| Disk | 3 GB free | 6 GB | The builder stage pulls the dep tree and `node_modules`; the final image is a slim Debian trixie with the release only |
| Toolchain | Pulled by the Dockerfile | | `hexpm/elixir:1.20.5-erlang-29.2.1` on Debian trixie as the builder, with Node 22.23.5 copied in from the `node:22.23.5-trixie-slim` image; nothing to install on the host but Docker. Builder and runner stay on trixie (OpenSSL 3.5) so the release offers post-quantum key exchange; the runner stage fails the build when it doesn't ([deploy.md](deploy.md#building-the-image)) |
| Network | Hex, npm, GitHub, Debian and PostgreSQL apt mirrors, `downloads.rclone.org` | | A build behind a proxy needs `HEX_MIRROR` and npm config as usual. The `rclone` stage downloads one pinned release and fails the build if its SHA-256 does not match the one in the `Dockerfile`. Precompiled NIFs and the tailwind binary come from GitHub releases; a failed download is retried for about 4 minutes before the build fails, tunable with the `KILN_FETCH_ATTEMPTS` and `KILN_FETCH_BACKOFF` build args ([deploy.md](deploy.md#building-the-image)) |

## Running the backup scripts on the host

The cron path ([backups.md](backups.md)) runs `scripts/backup.sh` and
`scripts/restore.sh` on whatever machine reaches the database, outside the
image. That machine needs:

| Tool | Used for | Notes |
|---|---|---|
| bash 3.2 or later | Both scripts | |
| `pg_dump`, `pg_restore`, `psql`, `createdb`, `dropdb` (the Postgres client package) | `db`, `all`, `restore.sh db`, `drill` and `end-access` | **At least the server's major version**, as in the image, whose client is 18. To restore a dump the app took, 18 or newer: `pg_restore` may refuse a dump written by a newer `pg_dump`. `restore.sh` with `RESTORE_KEEP_ADMIN` also needs `psql` 15 or later, whatever the server's version, and refuses an older one before it changes anything ([backups.md](backups.md#environment-reference)). `restore.sh db` and `drill` run `createdb` on the server `RESTORE_DATABASE_URL` names, and the `dropdb` command the drill prints when it ends targets that server too ([backups.md](backups.md#restore-into-a-new-database-or-in-place)) |
| GNU tar or bsdtar | Media parts | busybox tar is refused before any media part is written: it cannot read the NUL-separated file list each part is built from. In `backup.sh all` the database dump runs first, so it is kept and verified, and `manifest.json` records the refusal |
| `gzip`, `stat` (GNU or BSD), `xargs`, `mktemp`, `head` | Media parts | Standard on Debian, Ubuntu and macOS |
| `sha256sum`, or `shasum` on macOS | Checksum sidecars, `verify`, `restore.sh media`, `db` and `drill` | |
| `df` that takes `-P`, and `awk` | `db`, `media`, `all` | The free-space check before the dump and before the media parts. A `df` that fails or prints something unexpected is warned about and the run goes ahead; `BACKUP_FREE_SPACE_CHECK=false` skips the check ([backups.md](backups.md#media-backups-in-parts-2218)) |
| `ps` that takes `-o … -p`, or `/proc` | `db`, `media`, `all` | Lets the background loop of a run killed with `kill -9` stop the `pg_dump`, `tar` or `rclone` it left running, and check that the PID is still that program first. Without either it goes by the PID alone ([backups.md](backups.md#when-a-cron-run-is-killed-outright-2478)) |
| `rclone` | Off-site copy | Only with `BACKUP_RCLONE_REMOTE` set |
| `curl` | `BACKUP_PING_URL` | Only with that set |
| `age` 1.3 or later, with `age-keygen` | Encrypting backups: `backup.sh db`, `media` and `all` with any of `BACKUP_ENCRYPTION_KEY_FILE`, `BACKUP_ENCRYPTION_KEY`, `BACKUP_ENCRYPTION_RECIPIENT` or `BACKUP_ENCRYPTION_RECIPIENT_FILE` set. Decrypting encrypted (`.age`) backups: `restore.sh db`, `drill` and `media`, and `backup.sh verify` with `BACKUP_ENCRYPTION_KEY_FILE` or `BACKUP_ENCRYPTION_KEY` set | Only with backup encryption set, or to restore or verify encrypted backups. With a variable set and no such `age`, `backup.sh` stops before it dumps anything, rather than write a plaintext backup ([backups.md](backups.md#encrypting-backups)). Not in the image, which runs neither script. Debian 13's `age` package is 1.2.1 and Ubuntu 24.04's is older, and neither reads post-quantum keys: install an upstream release ([backups.md](backups.md#restoring-an-encrypted-backup)). Both scripts check for it, with a post-quantum round trip, before they encrypt or decrypt, and refuse an older one. The app's own in-app backups don't use it: they encrypt in the release's VM. `bin/backup verify` and `bin/backup preflight` don't use it: they decrypt in the release's own VM, which needs OTP built against OpenSSL 3.5 or later (the image's) ([backups.md](backups.md#check-an-encrypted-backup-before-you-restore-it)) |

Disk: room in `BACKUP_DIR` for the retained backups, plus the file lists the
media phase builds in `TMPDIR` (default `/tmp`). Both the script and the app
refuse a backup up front when `BACKUP_DIR` lacks room for the estimated dump
or media, plus 10% and a 256 MB margin. With backup encryption on, a dump
needs about twice its estimate (its plaintext and its encrypted copy are on
disk together for a while), and a media set its size plus its largest part.

The database URL the scripts read needs its TLS mode in it
(`?sslmode=require` or `verify-full`), since the scripts can't see the app's
`DATABASE_SSL`, and must not carry `sslpassword`
([backups.md](backups.md#which-database-url-the-backup-tools-accept-2719)).

What CI tests. `scripts/backup.sh`, `restore.sh` and `staging.sh` are tested
under three combinations of bash and tar:

| bash | tar | Where |
|---|---|---|
| 5 (the runner's) | GNU tar | The `test` shards, a required check |
| 3.2.57, built from the pinned GNU tarball by `scripts/ci/build_bash32.sh` | GNU tar | The `backup_scripts_portability` job, not a required check yet |
| 5 | bsdtar (libarchive) | The `backup_scripts_portability` job, not a required check yet |

Both `backup_scripts_portability` legs also check that busybox tar is refused.
BSD `stat -f %z`, BSD `xargs` and macOS bsdtar's AppleDouble (`._`) members
are checked only when a developer runs the tests on a Mac: there is no macOS
leg, because setup-beam has no macOS builds.
[Contributing](../CONTRIBUTING.md#run-the-backup-script-tests-under-every-shell-and-tar)
says how to run the other legs locally.

## Developing on it

| | Requirement | Notes |
|---|---|---|
| Elixir / OTP | **1.20.5 on OTP 29.2.1**, exactly as `.tool-versions` says; `mix.exs` requires `~> 1.20` | The floor is 1.20 rather than 1.19 because 1.20's `mix format` breaks some lines differently, so a tree formatted on one fails the other's formatting check. CI and the release image run the same pins, so the dialyzer that runs in CI is the one you run locally |
| Node.js | **22.23.5**, pinned in `.tool-versions` and read by CI and the Dockerfile (`NODE_VERSION`) | Only for building assets: the editor bundles TipTap from `assets/node_modules`. Not needed at runtime. An overlay that builds Kiln from source should pin the same version in its own `.tool-versions`. The `examples/astro-blog` consumer needs 22.23.4 or later (astro 7.4.7) |
| Postgres | 17 with `vector`, via `docker compose up -d postgres` | The compose file runs `pgvector/pgvector:pg17`. Two test suites running at once against one server can exhaust Postgres's default 100 connections; raise `max_connections` or run them one at a time. `mix kiln.test.fast` runs several workers at once and needs up to 64 connections with four workers on a 16-core machine ([Run the suite in parallel locally](../CONTRIBUTING.md#run-the-suite-in-parallel-locally)) |
| Docker | Any recent Docker or compatible | For Postgres and the optional profiles; the app itself runs on the host |
| libvips | `brew install vips` / `apt install libvips-dev` | `vix` builds against it; image tests need it |
| Build tools | `build-essential` / Xcode command-line tools | `bcrypt_elixir`, `picosat_elixir`, `vix` and `y_ex` compile native code |
| Checkout path | **No spaces** | `picosat_elixir`'s Makefile splits absolute paths at a space; the error blames a missing gcc. `mix setup` refuses such a path up front |
| RAM | 4 GB | A full `mix compile` with tests and dialyzer; `KILN_ML=1` wants more |
| Disk | 1 GB for a lean dep tree; 2 GB with `KILN_ML=1` | `deps/exla` alone is most of the difference |

`mix setup` runs `deps.get`, `ash.setup` and `assets.setup`, and
`mix kiln.toolchain.check` confirms the installed Elixir and OTP match the
pins. A running instance reports its own build, commit and toolchain on
`/editor/system`.

## Browsers

The console is built on LiveView and Tailwind 4 and targets current
evergreen browsers; there is no stated floor older than that. The public site
a Kiln renders is plain HTML and works everywhere the theme does.
