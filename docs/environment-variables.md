# Environment variables

This is the canonical list of every environment variable KilnCMS reads, with a
pointer to the line that reads each one. It is long because the surface is
genuinely large — but almost none of it is something you have to decide.

**Read it in this order:**

1. **[Required (3)](#required-3)** — the only variables without which a
   production release refuses to start. There are three.
2. **[Common (10)](#common-10)** — not required, but what a real deployment
   usually sets. A short list, with a one-line reason for each.
3. **[Everything else](#everything-else)** — the other 230, grouped by the
   feature they configure. Every one is optional and has a default, so you can
   skip a whole section by not using the feature it configures.

Variables are read at boot by [`config/runtime.exs`](../config/runtime.exs),
which executes for releases after compilation and before the system starts. That
file is an index: the configuration itself lives in per-concern fragments under
[`config/runtime/`](https://github.com/The-Verscienta/kiln_cms/tree/main/config/runtime), and the "Where it's read" column points
into whichever one holds the read.

> **Scope.** Most variables only take effect when `config_env() == :prod` (i.e. in
> a `mix release` / `MIX_ENV=prod` build). In dev and test, sensible defaults from
> `config/dev.exs` and `config/test.exs` are used instead, so you do not need to
> set these locally. The exceptions — read in *every* environment, because they
> sit outside the `config_env() == :prod` fragments — are:
>
> `PHX_SERVER`, `PORT`, `CSP_IMG_SRC`, `UNSPLASH_ACCESS_KEY`, `BREACHED_PASSWORD_CHECK`, `CORS_ORIGINS`,
> `KILN_READING_TIME_WPM`, `VISUAL_EDITING_ENABLED`, `KILN_CONSOLE_HOST`, the `KILN_API_CACHE*` and
> `KILN_CDN_PURGE_*` and `KILN_SCANNER_BLOCKING*` groups, `KILN_API_REJECT_INVALID_BEARER`,
> `KILN_LINK_CHECK_CRON` /
> `KILN_LINK_CHECK_USER_AGENT`, `KILN_TASK_DIGEST_CRON`,
> `KILN_OBAN_RESCUE_AFTER_MINUTES`,
> `KILN_OCCURRENCE_SWEEP_CRON` / `KILN_OCCURRENCE_BACKFILL_ON_BOOT`,
> `KILN_FEDERATION_NONCE_SWEEP_CRON`, `KILN_HEALTH_SWEEP_CRON`,
> `KILN_SECURITY_LOG_PRUNE_CRON` / `KILN_SECURITY_LOG_MIN_RETENTION_DAYS` /
> `KILN_INSTANCE_SECURITY_LOG_RETENTION_DAYS`,
> `KILN_CRAWLER_RANGES_CRON`, `KILN_PRIVATE_ARGS_SCRUB_CRON`, `KILN_FORM_RETENTION_CRON`,
> `KILN_FORM_FILE_SWEEP_CRON`,
> `KILN_REGISTRATION_EXPIRY_CRON`, `KILN_ADMIN_ALLOWLIST_LAPSE_CRON`,
> `KILN_BILLING_WEBHOOK_PURGE_CRON` / `KILN_BILLING_WEBHOOK_EVENT_RETENTION_DAYS`, `KILN_BILLING_RECONCILE_CRON`,
> `KILN_DOCUMENT_EVENT_PRUNE_CRON` / `KILN_DOCUMENT_EVENT_RETENTION_DAYS`,
> `KILN_INDEXNOW_SWEEP_CRON`, `KILN_READBACK_SWEEP_CRON`, `KILN_MEDIA_DERIVE_SWEEP_CRON`, `PRESENTATION_PREVIEW_URL`, the `KILN_UPDATE_*`
> group (plus `KILN_PIN_PATH`), `KILN_PLUGIN_HEALTH_CHECK` /
> `KILN_SECURITY_NOTICES_URL` / `KILN_PLUGIN_STALE_MONTHS`, `KILN_ANALYTICS_REFERRERS`,
> `KILN_ANALYTICS_LOW_COUNT_THRESHOLD`, `SENTRY_DSN` / `SENTRY_ENV` /
> `RELEASE_VSN`, the `OTEL_*` group, `BACKUP_LOCAL_DESTINATION_ROOTS`, and the
> `BACKUP_S3_PRIVATE_HOSTS` / `BACKUP_SFTP_PRIVATE_HOSTS` /
> `BACKUP_WEBDAV_PRIVATE_HOSTS` lists.
>
> Several more are read in every environment **except `:test`**, where they are
> skipped so the suite cannot depend on a developer's exported shell:
> `BREACHED_PASSWORD_POLICY`, `KILN_ADMIN_ALLOWLIST_DISABLED`, the `CHALLENGE_*`
> group (except `CHALLENGE_SECRET_KEY`, which only matters once a provider is
> named), `KILN_CHALLENGE_DISABLED` and `KILN_SIGN_IN_INSTANCE_CHALLENGE`, `KILN_ENV_LABEL` / `KILN_ENV_COLOR`, `EMBED_ORIGINS` / `EMBED_ORIGINS_LOCKED`,
> `KILN_AUDIT_ANCHORS_ENABLED`, `KILN_AUDIT_ANCHOR_EVERY_WRITE`, the
> `KILN_GOVERNANCE_WITNESS*` group (plus `KILN_GOVERNANCE_CHECKPOINT_CRON`), and
> the `KILN_PROVENANCE_*` group, the `KILN_DEMO_*` group, the `KILN_BOT_BUDGET_*` group, the `CLAMAV_*` group, `KILN_CRAWLER_VERIFICATION`, and `KILN_CRAWLER_RANGES`. `MIX_TEST_PARTITION` and `KILN_STRICT_TEST`
> are the reverse — test-only. `KILN_ML` is neither: it is read at **build** time, by
> `mix.exs` itself.

## Required (3)

Exactly three variables stop a production boot. Nothing else in this document
does: every other variable has a default, and a release that sets only these
three starts and serves.

| Variable | Purpose | Where it's read |
|----------|---------|-----------------|
| `DATABASE_URL` | Postgres connection string, e.g. `ecto://USER:PASS@HOST/DATABASE`. Raises if missing. The in-app backup, the demo reset and `scripts/backup.sh` give it to `pg_dump` as `postgres://`, with the password in `PGPASSWORD`, `ssl=false` as `sslmode=disable` and Ecto's `pool_size`, `timeout` and `idle_interval` left out; a `key=value` string with a password, or a URL with `sslpassword` (a client key's passphrase, which libpq can only read from the command line), is refused there ([backups.md](backups.md#which-database-url-the-backup-tools-accept-2719)). | [`config/runtime/prod/database.exs:11`](../config/runtime/prod/database.exs#L11) |
| `SECRET_KEY_BASE` | Signs/encrypts session cookies and every `Phoenix.Token` (preview links, content-password grants, `/api/sync` and change-feed cursors, upload and backup-download tokens, among others), keys the signature on keyset pagination cursors, keys the HMAC that rate-limit counters and crawler sightings store each client address or account key under (#3501), keys the address check in sign-in unlock links and the HMAC of emailed enrollment codes, signs image-transform URLs when `KILN_IMAGE_TRANSFORM_KEY` is unset, and encrypts the key material `KilnCMS.Keys.Vault` stores (#3511). Every node needs the same value. Generate with `mix phx.gen.secret`. Raises if missing. A production boot warns (never refuses) when the value looks weak: one of the values committed in `config/dev.exs` or `config/test.exs`, under 64 bytes, under about 256 bits for its length and characters, or repeating itself (#3827, `KilnCMS.Config.SecretStrength`); the warning never includes the value. Changing it is a procedure, not an edit: see [secrets-rotation.md](secrets-rotation.md#secret_key_base) for everything it breaks. | [`config/runtime/prod/web.exs:16`](../config/runtime/prod/web.exs#L16) |
| `TOKEN_SIGNING_SECRET` | Signs authentication tokens (AshAuthentication). Raises if missing. | [`config/runtime/prod/web.exs:287`](../config/runtime/prod/web.exs#L287) |

Those three are derived from the code rather than maintained by hand: they are
the only raises a `:prod` evaluation of the runtime config reaches with nothing
else set, and a test pins that. A handful more raise **once you opt into the
feature they belong to**, which is a different promise: setting `S3_BUCKET` without
`S3_PUBLIC_BASE_URL`, `AWS_ACCESS_KEY_ID` or `AWS_SECRET_ACCESS_KEY` raises, as
does `MAIL_MODE=smtp` without `SMTP_HOST`, `MAIL_MODE=direct` without
`MAIL_FROM_EMAIL`, and any `MAIL_MODE` that is neither. Leave the feature alone
and none of them applies.

## Common (10)

Not required — a release boots without every one of these — but these are the
ones a real deployment usually sets, and the ones worth reading before you go
looking through [Everything else](#everything-else). Each links to its full row.

| Variable | Why you probably want it | Details |
|----------|--------------------------|---------|
| `PHX_HOST` | Your public hostname. Left unset it is `example.com` (or, on Render, Railway and Fly, the platform's own hostname), and every generated link, email URL **and LiveView socket origin check** uses that — so the console appears to load and then silently fails to connect. | [server & networking](#server-and-networking) |
| `PHX_SERVER` | A release that does not set it boots, answers `bin/kiln_cms rpc`, and keeps the container healthcheck green while serving no HTTP at all. `bin/server` sets it for you. | [server & networking](#server-and-networking) |
| `PORT` | The port to bind, when `4000` is not what your platform routes to. | [server & networking](#server-and-networking) |
| `POOL_SIZE` | Postgres pool size. The default of `10` is shared by web requests *and* Oban workers, so a busy instance wants more. | [server & networking](#server-and-networking) |
| `TRUSTED_PROXIES` | Behind a proxy (Coolify, Traefik, nginx, a load balancer) every request appears to come from the proxy, so per-IP rate limiting and the brute-force protection on `/sign-in` collapse into one shared bucket. Nothing errors. With no proxy at all, set it to `none`. | [server & networking](#server-and-networking) |
| `DATABASE_SSL` | On by default, and worth knowing before you turn it off: it is the switch a typo used to silently disable (#606). | [database TLS](#database-tls) |
| `MAIL_MODE` | Without it **no email leaves the deployment** — invitations, password resets and digests are queued, fail in Oban, and retry forever. Nothing raises. | [outbound email](#outbound-email) |
| `MAIL_FROM_EMAIL` | The address mail is sent from; its domain is the sending and DKIM-signing domain under `MAIL_MODE=direct`. | [outbound email](#outbound-email) |
| `S3_BUCKET` | Object storage. Without it (or `KILN_MEDIA_ROOT` on a mounted volume) uploads live on the container's local disk, which a redeploy discards. | [object storage](#object-storage-s3-compatible) |
| `SENTRY_DSN` | Error tracking. It is also the only sink that receives the boot-time configuration warnings described under [On/off variables](#boolean-variables) — without it a mistyped variable is one line in `docker logs`. | [error tracking](#error-tracking-sentry) |

## Everything else

The full surface, grouped by the feature it configures. Everything below is
optional: unset means the feature is off or keeps the default named in its row.

### server and networking

| Variable | Default | Purpose | Where it's read |
|----------|---------|---------|-----------------|
| `PHX_SERVER` | unset ⇒ no HTTP | Set to start the web server in a release; without it the release boots but does not serve HTTP. The generated `bin/server` script sets this for you. **Presence-checked, not parsed** — the partial exception to the on/off rules above. *Any* value starts the server, including a blank `PHX_SERVER=` and an unrecognized one, because Phoenix documents this as "any truthy value" and reading a declared-but-empty variable as "serve nothing" is a silent outage. The one rule it does honour is the off-spellings: `false`/`0`/`no`/`off` keep the server off, where they used to start it anyway. | [`config/runtime.exs:67`](../config/runtime.exs#L67) |
| `PHX_HOST` | the platform's hostname, else `example.com` | Public hostname used to generate URLs and validate socket origins — wrong values break links, emails, **and LiveView socket connections**. Bare hostname; any `https://` prefix or trailing `/` is stripped. Unset or blank, it falls back to the hostname a one-click platform provides (#1529): `RENDER_EXTERNAL_HOSTNAME`, then `RAILWAY_PUBLIC_DOMAIN`, then `<FLY_APP_NAME>.fly.dev`; with none of those, `example.com`, so on any other host it is effectively required. See [deploy-platforms.md](deploy-platforms.md). | [`lib/kiln_cms/config/host.ex:80`](../lib/kiln_cms/config/host.ex#L80) |
| `PUBLIC_BASE_URL` | `https://<PHX_HOST>` | The origin every absolute **public** link is built from (#1833): sitemap, RSS/Atom feeds, canonical tags and JSON-LD, link-preview images (`og:image`, `twitter:image`, and `social.image` in the `json` artifact, #2258), `llms.txt`, embed snippets, preview links, newsletter confirmation emails, site SSO callbacks, federation, static export and the provenance origin. The default org uses it as-is; another org keeps its scheme and port with `<slug>.<TENANT_BASE_HOST>` as the host, and an org's custom domain replaces the host. **Unset, it is derived from `PHX_HOST`** exactly as the endpoint's own URL is (`https`, port 443), so most deployments never set it. Set it only when the public site is served from a different origin than `PHX_HOST` — another host, a non-default port, or plain `http`. Must be an origin and nothing else (`https://cms.example.com`): a trailing `/` is dropped, but a path, query, fragment or credentials **refuses to boot**, naming the variable. Kiln warns at boot (log and Sentry) when it resolves to `localhost` or a loopback address. Blank counts as unset. Production only; dev and test use `http://localhost:4000`. | [`lib/kiln_cms/config/public_base_url.ex:54`](../lib/kiln_cms/config/public_base_url.ex#L54) |
| `PORT` | `4000` | HTTP listen port the Bandit server binds to. 1 to 65535; a blank value keeps `4000`, and anything else unreadable keeps it and warns. | [`config/runtime.exs:76`](../config/runtime.exs#L76) |
| `CHECK_ORIGINS` | unset | Comma-separated **extra** origins allowed to open LiveView/channel sockets, for when the app is served from more than one hostname (e.g. mid domain migration). Entries may be full origins (`https://cms.example.com`), scheme-less (`//cms.example.com` — any scheme/port), or bare hosts (normalized to `//host`). The `PHX_HOST` origin is always allowed. Unset ⇒ only `PHX_HOST` may connect. | [`config/runtime/prod/web.exs:42`](../config/runtime/prod/web.exs#L42) |
| `CORS_ORIGINS` | unset | Comma-separated allowlist (or `*`) of origins allowed cross-origin **HTTP** reads of the headless API (`/api/*`, `/gql`). Read in every environment; without it prod stays same-origin-only. Does not affect sockets — that's `CHECK_ORIGINS`. See [`KilnCMSWeb.CORS`](../lib/kiln_cms_web/cors.ex). | [`config/runtime/cross_origin.exs:16`](../config/runtime/cross_origin.exs#L16) |
| `EMBED_ORIGINS` | unset ⇒ same-origin only | Comma-separated allowlist of sites permitted to **iframe** an embeddable form (`/forms/:slug/embed`) — sets that page's CSP `frame-ancestors`. **Unset (or blank) means same-origin only, so cross-site embedding is off until you set it** (#562 — the default used to be `*`). `*` re-opens it to any site; that is a clickjacking surface, since form submission is deliberately CSRF-free. This is the **default** for forms that do not set their own allowlist in the builder's Embed tab; on a multi-org deployment set it there instead, or this variable has to be the union of every org's embedders and every org's forms become framable by all of them (#648). **On a multi-org deployment it is also the ceiling** unless `EMBED_ORIGINS_LOCKED=false` (#1618, below): list every site any org may allow here, and let each org's own list narrow it — an org cannot open a site this variable does not name. See [`KilnCMSWeb.Embed`](../lib/kiln_cms_web/embed.ex) and [forms.md](forms.md#embedding-on-another-site). | [`config/runtime/cross_origin.exs:28`](../config/runtime/cross_origin.exs#L28) |
| `EMBED_ORIGINS_LOCKED` | unset (auto) | Make `EMBED_ORIGINS` a **ceiling** as well as a default (#1133): a form's or an org's own embed allowlist (#648, #1131) may narrow it but not reach outside it — an admin's write naming an origin the ceiling does not cover is refused (naming the entry, never the ceiling), and the served `frame-ancestors` is clamped to it, so a list saved before the cap was turned on takes no effect beyond it. **Unset, it is automatic (#1618): off while the deployment has one organization, on as soon as a second exists** — with no restart, and on every node, following the same organization count as `TENANT_STRICT_HOST`. `true` forces it on; `false` forces it off, which is what every release before 0.11 did. If Kiln cannot count its organizations yet (it booted while the database was unreachable), auto counts as locked until the count succeeds. Off, the #1130/#1131 behaviour is unchanged. `EMBED_ORIGINS=*` under the cap is a ceiling of everything; **`EMBED_ORIGINS` unset under it closes cross-site framing deployment-wide** — so on a multi-org deployment that never set `EMBED_ORIGINS`, every form and site allowlist is clamped to same-origin and no other site can frame any form until you set `EMBED_ORIGINS` (or `EMBED_ORIGINS_LOCKED=false`). Stored lists are never rewritten; Kiln warns at boot, when the second organization is created, and on `/editor/system` while any of them names a site outside the ceiling. Parsed by the shared [on/off rules](#boolean-variables); only a recognized spelling writes config. See [`KilnCMS.Forms.EmbedCeiling`](../lib/kiln_cms/forms/embed_ceiling.ex) and [forms.md](forms.md#embedding-on-another-site). | [`config/runtime/cross_origin.exs:42`](../config/runtime/cross_origin.exs#L42) |
| `VISUAL_EDITING_ENABLED` | `true` | Set to an off-spelling to disable the visual-editing bridge (#355): the annotated preview route (`/api/visual-editing/:type/:slug`) 404s and the live-preview socket (`/ws/bridge`) refuses. Which origins may use the bridge (annotated read, write API, socket) is governed by **`CORS_ORIGINS`** — the bridge is cross-origin *to a different app*, so it uses that allowlist, not `CHECK_ORIGINS` (same-app extra hosts). See [visual-editing-bridge.md](visual-editing-bridge.md) and [`KilnCMS.VisualEditing`](../lib/kiln_cms/visual_editing.ex). | [`config/runtime/delivery.exs:30`](../config/runtime/delivery.exs#L30) |
| `REQUIRE_AV_METADATA_STRIP` | `false` | Refuse a video or audio upload whose container metadata could not be stripped, instead of storing it as it arrived and logging a warning (#820). An MP4 off a phone carries GPS coordinates, device model and OS version, and a local wall-clock creation date; Kiln remuxes those away with `ffmpeg -map_metadata -1` when ffmpeg is present. **Only set this to `true` on a host that has ffmpeg** — without it, every A/V upload is refused. Off by default because flipping it for existing deployments would be exactly that outage, silently, on upgrade; see the guarantee table in [media-pipeline.md](media-pipeline.md). One case ignores this setting: an upload that cannot be stripped because the temp filesystem is out of space is refused either way (#1100), since that failure is transient and retrying works. | [`config/runtime.exs`](../config/runtime.exs) |
| `KILN_CONSOLE_HOST` | unset | Serve the editor console only from console hosts (#740): this host is the **default org's** console (never refused, even under `TENANT_STRICT_HOST`), and **`<slug>.<this host>` is each other org's** (#1688) — a derived name, so point this host and `*.<this host>` at Kiln in DNS and TLS. A console route on an org's site redirects (`GET`) to that org's console host or 404s; tenant content is never served on a console host (the bare host goes to `/editor`); shared routes — sign-in/account, the headless APIs, previews, media download/stream, probes — serve on both. Which routes are which is `KilnCMSWeb.Surface`, pinned by a test. Console hosts are admitted to the socket origin check automatically. **Put it under `PHX_HOST`** (e.g. `console.<PHX_HOST>`): passkeys' relying-party ID is the `PHX_HOST` host, and a browser only accepts it on hosts under it — outside, the console has no passkey sign-in and Kiln warns at boot. See [multi-tenancy.md](multi-tenancy.md#serving-the-console-from-its-own-host) and [code-injection.md](code-injection.md#read-this-before-granting-the-role). **Unset on a deployment with more than one organization, Kiln warns** at boot, when the second org is created, and on `/editor/system` (#1661): an org admin's code injection is then same-origin with the console, and can act as any editor who opens that site signed in. [Backup downloads](backups.md#download-the-files-of-a-backup) are refused there until it is set (part of #2225). | [`config/runtime/delivery.exs:43`](../config/runtime/delivery.exs#L43) |
| `KILN_AV_STRIP_MODE` | `sync` | `deferred` moves the A/V metadata strip off the upload request (#1122): the upload is staged to **private** storage as a quarantined `MediaItem` — invisible to every non-editor read (policy, not a UI filter), a 404 on `/media/:id/download` and `/stream`, its public `url` pointing at nothing — and `KilnCMS.Media.AVStripWorker` strips, promotes the stripped copy to the public key, releases the quarantine and only then enqueues derivation. Needs private storage (the Local adapter always has it; S3 needs a private bucket) and falls back to `sync` with a one-time warning otherwise. `sync` is the bounded synchronous path (#1112). Failure outcomes and `REQUIRE_AV_METADATA_STRIP` apply the same, one step later. See [media-pipeline.md](media-pipeline.md#the-deferred-strip-behind-a-quarantine-1122). | [`config/runtime/media.exs:34`](../config/runtime/media.exs#L34) |
| `KILN_MEDIA_QUARANTINE_REAPER_CRON` | `20 * * * *` | When `KilnCMS.Media.QuarantineReaper` runs (#1122): removes a quarantined upload — row purged, then its private blob deleted — once it is older than `KILN_MEDIA_QUARANTINE_MAX_AGE_HOURS` **and** the store Kiln put it in confirms its file is gone or its deferred strip failed 5 times while storage was answering (#3990; [details](media-pipeline.md#a-held-upload-whose-strip-ran-out-of-attempts)). Runs on the `media_maintenance` queue. `false` disables the schedule. | [`config/runtime/media.exs:43`](../config/runtime/media.exs#L43) |
| `KILN_MEDIA_QUARANTINE_MAX_AGE_HOURS` | `24` | The **minimum** age of a quarantined upload the reaper may remove (#1122, #3990). Age alone removes nothing: an upload whose store is away waits past it. Positive integer. | [`config/runtime/media.exs:47`](../config/runtime/media.exs#L47) |
| `KILN_MEDIA_DERIVE_SWEEP_CRON` | `35 * * * *` | Oban cron expression for the sweep that asks again for the poster, duration or variants of media whose processing met a storage outage (#3295, `KilnCMS.Media.DeriveSweepWorker`; [After a storage outage](media-pipeline.md#after-a-storage-outage)). Runs on the `media_maintenance` queue, so a deployment with its own `queues:` list must add that queue. `false` (or any [off-spelling](#cron-variables), or blank) removes it, and such an item then stays as it is until you [ask by hand](media-pipeline.md#process-media-again-by-hand). The same sweep asks again for the [metadata strip of a held upload](media-pipeline.md#a-held-upload-whose-strip-ran-out-of-attempts) (#3990); with it off, nothing does. Read in every environment; the end-to-end config turns it off. | [`config/runtime/schedules.exs:233`](../config/runtime/schedules.exs#L233) |
| `KILN_IMAGE_TRANSFORM_KEY` | unset ⇒ derived from `SECRET_KEY_BASE` | HMAC key for **signed** on-the-fly image transform URLs (`/media/:id/t/…`). A signed URL may ask for any size within the hard limits; an unsigned one only for the allowlist. Unset, Kiln derives a key from `SECRET_KEY_BASE` — enough for a theme or overlay that signs in-process through `KilnCMSWeb.MediaComponents.transform_img/1` (Kiln's stock templates sign nothing; they serve the stored variants), but nothing outside Kiln can sign. Set it (at least 32 characters; `mix phx.gen.secret 32`) to let a **server-side** frontend sign with the JS SDK or `KilnClient`. It is a secret: never ship it to a browser. Shorter values refuse to boot. Rotating it (or `SECRET_KEY_BASE`, when unset), or setting it for the first time, invalidates every signed URL already embedded in pages; set it before your first `SECRET_KEY_BASE` rotation so that rotation leaves them alone ([secrets-rotation.md](secrets-rotation.md#signed-image-urls)). See [media-pipeline.md](media-pipeline.md#on-the-fly-transforms). | [`config/runtime/media.exs:62`](../config/runtime/media.exs#L62) |
| `KILN_IMAGE_TRANSFORM_UNSIGNED` | `true` | Set to an off-spelling to serve **only signed** transform URLs — every unsigned `/media/:id/t/…` becomes a 403. On by default: unsigned URLs are held to an allowlist of sizes, aspect ratios and qualities (the SDKs snap to it), which is what lets a browser build them. Parsed by the shared [on/off rules](#boolean-variables). | [`config/runtime/media.exs:82`](../config/runtime/media.exs#L82) |
| `KILN_IMAGE_TRANSFORM_AUTO_AVIF` | `false` | Let `fm_auto` answer AVIF to a browser that accepts it (otherwise it stops at WebP). Off by default because an AVIF encode costs roughly ten times a WebP one; an explicit `fm_avif` works either way. Parsed by the shared [on/off rules](#boolean-variables). | [`config/runtime/media.exs:89`](../config/runtime/media.exs#L89) |
| `PRESENTATION_PREVIEW_URL` | unset | The external front end's URL template for the Presentation console (`/editor/presentation/:type/:slug`, #355) — placeholders `{path}`/`{type}`/`{slug}`/`{locale}` (a bare base URL gets `{path}` appended). Unset ⇒ the console shows a setup hint. The front-end origin is derived from this for `postMessage` validation. See [visual-editing-bridge.md](visual-editing-bridge.md#the-presentation-console-side-by-side-editing) and [`KilnCMSWeb.Presentation`](../lib/kiln_cms_web/presentation.ex). | [`config/runtime/updates.exs:16`](../config/runtime/updates.exs#L16) |
| `POOL_SIZE` | `10` | Ecto database connection pool size. See the pool-sizing formula in [`docs/performance.md`](performance.md). A positive integer; a blank value keeps `10`, and anything else unreadable keeps it and warns. | [`config/runtime/prod/database.exs:47`](../config/runtime/prod/database.exs#L47) |
| `ECTO_IPV6` | unset | Set to an on-spelling to connect to Postgres over IPv6. | [`config/runtime/prod/database.exs:17`](../config/runtime/prod/database.exs#L17) |
| `PREVIOUS_SECRET_KEY_BASE` | unset | Set **only while rotating `SECRET_KEY_BASE`** (#1487): the old value, next to the new `SECRET_KEY_BASE`. `KilnCMS.Keys.Vault` then still opens the key material it stored under the old secret (every column `mix kiln.vault.reencrypt` walks: the DKIM key, social credentials, billing secrets, the ActivityPub actor key, the generated provenance keys, webhook secrets, each site's own relay password, SSO client secret, push key, Meilisearch, AI and storage keys, backup destination credentials and authenticator app seeds), and the sealed arguments of queued mail and automation jobs, and every new write uses the new one. `mix kiln.vault.reencrypt` (or `KilnCMS.Release.reencrypt_vault/1`) uses it by default to move those values across. Unset it once a dry run reports nothing left to re-encrypt. This covers the vault only: session cookies, `Phoenix.Token`s (`/api/sync` and change-feed cursors among them), keyset pagination cursors, the rate-limit and crawler-sighting keys (#3501; every budget, sign-in pause and sighting starts again), sign-in unlock links and emailed enrollment codes mailed before the switch, and image-transform URLs signed under the derived key (#3511) are still a hard cutover. A blank value, or one equal to `SECRET_KEY_BASE`, is ignored. See [secrets-rotation.md](secrets-rotation.md#secret_key_base). | [`config/runtime/prod/web.exs:274`](../config/runtime/prod/web.exs#L274) |
| `TRUSTED_PROXIES` | unset | Comma-separated addresses or CIDRs of **every** proxy between the visitor and Kiln, private ones included (e.g. `192.0.2.10,172.18.0.0/16`). When the connecting address is on it, `KilnCMSWeb.Plugs.ClientIp` takes the visitor's address from the one header `TRUSTED_PROXY_HEADER` names (`X-Forwarded-For` by default) for rate limiting, IP blocks and the security log. If visitors connect to Kiln **directly**, with no proxy, load balancer or CDN in front, set it to `none` (any case, on its own): a forwarding header is then the visitor's own, no header is believed, and [smart 404 blocking](ip-blocking.md#with-no-proxy-in-front) counts requests that carry one. A load balancer or CDN with a public address is a proxy too, so `none` is wrong there: the whole site would count as one visitor and could be blocked. Left unset, Kiln believes no header either, but can't tell such a visitor from a proxy nobody declared, so smart 404 blocking skips every request with a forwarding header. The [admin allowlist](admin-allowlist.md) and an API key's own networks are judged on the same address, so behind a proxy a key bound to networks is refused everywhere (or accepted from anywhere, if its networks include the proxy) until this (or `CLIENT_IP_HEADER`) is set. **If you run behind a proxy — Coolify, Traefik, nginx, a cloud load balancer — set this.** Unset there, every request carries the proxy's address, so every rate-limit bucket becomes one shared counter for the whole internet: one noisy client exhausts `:auth` (40/min) for everybody, and the per-IP brute-force protection on `/sign-in` stops being per-IP. Nothing errors, so the app logs a warning once per node the first time a forwarded request arrives while this is unset (#564). **Only a listed address counts as a proxy** ([ADR 0123](decisions/0123-only-a-listed-address-is-a-proxy-one-header-names-the-client-and-an-unnamed-client-passes-no-address-check.md)): a private range (`10/8`, `172.16/12`, `192.168/16`, `fc00::/7`) or loopback is skipped only when it is listed, and a header sent from an unlisted address is ignored. List the proxies' own addresses, not a wide range: a visitor whose address is inside a listed range (an office or VPN network inside `10.0.0.0/8`) is taken for a proxy, and is then unknown. `X-Forwarded-For` is read from the right, and the first entry that isn't listed is the visitor. If that entry isn't an address, or the header is missing, the visitor is unknown: rate limits count the proxy, and the admin allowlist and bound keys refuse the request, even when the proxy's own address is allowed. While this is set, they also refuse a request with a forwarding header from an unlisted address. A list with an entry that doesn't parse, with no entry in it (`,`), or with `none` beside anything else (`none,10.0.0.0/8`), trusts nothing and logs one error; a blank value counts as unset. The same rule serves `/live` handshakes through `ClientIp.resolve/2`, so a socket keys the bucket on the same client its HTTP request would have (#715, #934). How to check it: [Checking what Kiln sees](deploy-platforms.md#checking-what-kiln-sees). | [`config/runtime/prod/web.exs:99`](../config/runtime/prod/web.exs#L99) |
| `TRUSTED_PROXY_HEADER` | `x-forwarded-for` | The one header a proxy in `TRUSTED_PROXIES` is believed on: `x-forwarded-for`, `x-real-ip`, `x-client-ip` or `forwarded` (RFC 7239); case-insensitive. Name the header **your proxy writes itself**. If it writes only `X-Real-IP` and passes the visitor's `X-Forwarded-For` through, leaving this unset lets visitors choose their own address. `x-real-ip` and `x-client-ip` must arrive once, with one address. Live connections never receive `Forwarded` (a Phoenix limit), so with `forwarded` they can't see the visitor; prefer another header if your proxy can send one. Any other value believes **no** header and logs one error; boot is not refused. Kiln warns once per node when the header is missing but another one arrives, and when two name different visitors. No effect while `TRUSTED_PROXIES` is unset or `CLIENT_IP_HEADER` is honoured. See [ADR 0123](decisions/0123-only-a-listed-address-is-a-proxy-one-header-names-the-client-and-an-unnamed-client-passes-no-address-check.md). | [`lib/kiln_cms_web/plugs/client_ip.ex:685`](../lib/kiln_cms_web/plugs/client_ip.ex#L685) |
| `CLIENT_IP_HEADER` | unset | **Fly.io, Railway and DigitalOcean App Platform only** (#1548): take the client address for rate limiting from the platform proxy's own header instead of `X-Forwarded-For` — `fly-client-ip`, `x-real-ip` (Railway) or `do-connecting-ip`; case-insensitive. None of those platforms publishes its proxy's address range, so `TRUSTED_PROXIES` cannot be set there. A request header is trusted with no peer check, which is safe only when every request arrives through that platform's proxy, so it is **honoured only while that platform's own variables are present too**: `FLY_APP_NAME` and `FLY_MACHINE_ID`; `RAILWAY_SERVICE_ID` and `RAILWAY_ENVIRONMENT_ID`; or `APP_ID` holding an app id (bind it to `${APP_ID}` in the app spec — App Platform injects nothing of its own). Anywhere else, or with any other header name, it is ignored and one error is logged per node; boot is not refused. Without a list in `TRUSTED_PROXIES` (`none` is not a list), the admin allowlist and bound keys then refuse a request that carries a forwarding header. When honoured it wins over `TRUSTED_PROXIES`, which is then not read. A request without the header, or with anything but a single address in it, has no known visitor: rate limits count the address that connected, and the admin allowlist and bound keys refuse the request. Sockets see only `x-` headers, so Kiln copies the honoured header into its own `x-kiln-client-ip` for `/live`, `/ws/collab` and `/ws/bridge`, and strips that header from every request that arrives with it (#2494, [ADR 0115](decisions/0115-the-endpoint-copies-a-trusted-platform-client-address-header-into-an-app-owned-x-header-that-sockets-read-and-clients-can-never-set.md)): the `/sign-in` form's bucket, the IP block list and the [admin allowlist](admin-allowlist.md#behind-a-proxy) judge the visitor on sockets too. Set by `fly.toml` and `.do/app.yaml`; see [deploy-platforms.md](deploy-platforms.md#client-addresses-and-rate-limiting). | [`lib/kiln_cms_web/plugs/client_ip.ex:905`](../lib/kiln_cms_web/plugs/client_ip.ex#L905) |
| `DNS_CLUSTER_QUERY` | unset | DNS query for libcluster-style node discovery. | [`config/runtime/prod/web.exs:81`](../config/runtime/prod/web.exs#L81) |
| `KILN_READING_TIME_WPM` | `230` | Words per minute behind the `reading_time_minutes` calculation and the `reading_time()` computed-field function (#492). A non-positive or unparseable value keeps the default and warns on stderr. 230 is a mid-range figure for adult silent reading of English prose; a single rate is an English assumption, so see the caveat in [headless-consumer-guide.md](headless-consumer-guide.md#word-count-and-reading-time). | [`config/runtime/delivery.exs:16`](../config/runtime/delivery.exs#L16) |
| `CSP_IMG_SRC` | unset | Space-separated **extra** origins allowed in the browser CSP's `img-src` **and `media-src`** (#494) — needed when media serves from a CDN or media host on a different hostname than the site (e.g. `https://media.example.com`). Without it, `default-src 'self'` blocks a cross-host `<video>` as well as a cross-host `<img>`. See [media-pipeline.md](media-pipeline.md#production-storage-and-cdn). | [`config/runtime/console.exs:11`](../config/runtime/console.exs#L11) |

> **Note on ports.** The public URL is hardcoded to port `443`/`https`
> ([`config/runtime/prod/web.exs:248`](../config/runtime/prod/web.exs#L248)); the app itself listens
> on `PORT`. The expected topology is a TLS-terminating reverse proxy on 443
> forwarding to the app on `PORT`. Public links (`PUBLIC_BASE_URL`) follow the
> same rule unless you set that variable.

### background jobs (Oban)

| Variable | Default | Purpose | Where it's read |
|----------|---------|---------|-----------------|
| `KILN_OBAN_RESCUE_AFTER_MINUTES` | `180` | How long a job may stay `executing` before `Oban.Lifeline` decides its node died (a deploy killed it after the 15 s grace period) and makes it `available` again, or `discarded` once its attempts are spent (#1718). **Must exceed the longest legitimate job**: the rescue goes by time alone, so a live job older than this runs a second time. The longest bounded job is a backup (2 h). `false` switches the rescue off; a value that isn't a positive whole number warns on stderr and keeps `180`. See [deploy.md](deploy.md#jobs-interrupted-by-a-deploy). | [`config/runtime/schedules.exs:96`](../config/runtime/schedules.exs#L96) |

### API documentation (#567)

The OpenAPI 3 document and the Swagger UI explorer over it. Served in dev and
test; **off in a production build**, for the reason GraphQL introspection is —
since #330 the described surface includes the write routes, so the document is
a complete machine-readable map of the mutation API. It grants nothing (the Ash
policies and the API key's scope still enforce every route), but it removes the
guesswork.

Disabled, both paths answer **404** rather than 403: a 403 confirms the route
exists and is merely closed. The one exception is a request carrying an **API
key** (`Authorization: Bearer kiln_…`): the OpenAPI document answers it, and so
does `GET /api/graphql/schema.graphql` where introspection is off, so a client
author can run codegen against their own production site. The explorer never
does. The stock build's specs are also committed, at
[`docs/api/`](https://github.com/The-Verscienta/kiln_cms/tree/main/docs/api) —
see [api.md](api.md#machine-readable-specs).

| Variable | Default | Purpose | Where it's read |
|----------|---------|---------|-----------------|
| `API_DOCS_ENABLED` | on outside prod, **off in prod** | Serve `GET /api/json/open_api` and `GET /api/json/swaggerui`. Turn it on for a deployment that publishes a public API. Off, the document still answers a request carrying an API key; the explorer does not. | [`config/runtime/prod/web.exs:155`](../config/runtime/prod/web.exs#L155) |
| `GRAPHQL_INTROSPECTION_ENABLED` | on outside prod, **off in prod** | Answer GraphQL introspection (`__schema`/`__type`) on `/gql`, and serve `GET /api/graphql/schema.graphql` to anyone. Off, that SDL route still answers a request carrying an API key. | [`config/runtime/prod/web.exs:163`](../config/runtime/prod/web.exs#L163) |

### API caching and CDN purge

Anonymous reads of JSON:API, GraphQL `GET` and `/api/search` are marked
`public` with a body `ETag`, so a CDN in front of Kiln can answer them; any
request carrying a credential is `private, no-store` (see
[api.md](api.md#caching-and-cdns)). Read in every environment.

| Variable | Default | Purpose | Where it's read |
|----------|---------|---------|-----------------|
| `KILN_API_CACHE` | `true` | Set to an off-spelling to keep anonymous JSON:API/GraphQL/search responses at Plug's `private` default instead of `public`. Credentialed responses are `private, no-store` and every response carries `Vary: Accept, Authorization, Origin` either way. Parsed by the shared [on/off rules](#boolean-variables). See [`KilnCMSWeb.Plugs.PublicCache`](../lib/kiln_cms_web/plugs/public_cache.ex). | [`config/runtime/delivery.exs:54`](../config/runtime/delivery.exs#L54) |
| `KILN_API_CACHE_MAX_AGE` | `60` | `max-age`, in seconds, on a cacheable anonymous API response. Without `KILN_CDN_PURGE_URL` this is how stale a publish can look through a CDN. Positive integer. | [`config/runtime/delivery.exs:58`](../config/runtime/delivery.exs#L58) |
| `KILN_API_CACHE_SWR` | `60` | `stale-while-revalidate`, in seconds: how long a cache may keep serving an expired response while it refetches. Positive integer. | [`config/runtime/delivery.exs:62`](../config/runtime/delivery.exs#L62) |
| `KILN_CDN_PURGE_URL` | unset | When set, every `<type>.published`/`.unpublished`/`.updated` (and `release.published`) `POST`s the site's surrogate key here: body `{"tags": ["kiln-org-<id>"]}` (Cloudflare purge-by-tag) and header `Surrogate-Key: kiln-org-<id>` (Fastly purge-by-key). Coalesced per site, retried with backoff, sent through `KilnCMS.SafeFetch` — so in production it must be an `https://` URL that resolves to a public address. Unset, cached responses age out on `KILN_API_CACHE_MAX_AGE`. See [`KilnCMS.CDN`](../lib/kiln_cms/cdn.ex). | [`config/runtime/delivery.exs:73`](../config/runtime/delivery.exs#L73) |
| `KILN_CDN_PURGE_TOKEN` | unset | Credential for the purge request. Resolved at call time through the `KilnCMS.Keys` env provider; never logged. | [`config/runtime/delivery.exs:79`](../config/runtime/delivery.exs#L79) |
| `KILN_CDN_PURGE_TOKEN_HEADER` | `authorization` | Header the token goes in. `authorization` sends `Bearer <token>` (Cloudflare API tokens); any other name sends the bare token in that header, e.g. `fastly-key` for Fastly. | [`config/runtime/delivery.exs:82`](../config/runtime/delivery.exs#L82) |
| `KILN_API_REJECT_INVALID_BEARER` | `true` | When on (the default), an `Authorization: Bearer …` header whose token does not verify (a garbled, expired or foreign JWT) is answered `401` in the standard error envelope (`invalid_token`, with `WWW-Authenticate: Bearer error="invalid_token"`) on `/api/json`, `/gql` and the other `/api` routes, and refuses the connect (a `403` handshake) on the GraphQL WebSocket `/ws/gql`, where a `kiln_` API key counts as such a token, since that socket accepts only JWTs (#2634), and on the visual-editing bridge socket `/ws/bridge` for an `api_key` connect param that is not a `kiln_` key (a JWT, garbage, an empty value; #2870). Off, the request or connect is quietly served as anonymous, so a client with a broken credential reads public content and takes it for success (#2161); that was the default for the one release that introduced the flag. The scheme is matched case-insensitively, so a valid JWT under `bearer` or `BEARER` authenticates (#2632), and a bare `Bearer` counts as invalid; the `401` is `private, no-store` with `Vary: Authorization`, and on `/gql` its body is `{"errors":[{"message":…,"extensions":{"code":"unauthenticated"}}]}`. A request with **no** `Authorization` header, or another scheme, stays anonymous either way; a bad `Bearer kiln_…` API key is always `401`, and a bad `kiln_…` `api_key` on `/ws/bridge` is always refused: the flag never covers API keys. **On by default since the release after it shipped; `false` is an escape hatch kept for one more release, then removed, if the stale-token count is zero** (see [ADR 0017](decisions/0017-an-unverifiable-bearer-flips-on-a-minor-with-a-breaking-note-and-is-counted-first.md) and [ADR 0012](decisions/0012-headless-services-get-a-draft-write-api-key-scope-not-oidc-pass-through.md)), so use it only while you fix the client sending the stale token. That count is the `kiln_cms_api_invalid_bearer_count` metric (with `KILN_METRICS_ENABLED` on; see [Refused API credentials](observability.md#refused-api-credentials)). Parsed by the shared [on/off rules](#boolean-variables). See [`KilnCMSWeb.Plugs.ApiKeyAuth`](../lib/kiln_cms_web/plugs/api_key_auth.ex). | [`config/runtime/delivery.exs:91`](../config/runtime/delivery.exs#L91) |

### IndexNow (#2257)

Each site turns IndexNow on for itself at `/editor/indexnow`; these decide
whether the deployment submits at all. See [IndexNow](seo.md#indexnow).

| Variable | Default | Purpose | Where it's read |
|----------|---------|---------|-----------------|
| `KILN_INDEXNOW` | unset (`:auto`) | Whether publishing may submit changed URLs to `api.indexnow.org` (**an outbound HTTPS request** per site, at most one in flight, after a 60-second debounce). Unset, a production build submits unless `KILN_ENV_LABEL` is set: a labelled staging, preview or demo deployment does not. `true` or `false` decides outright. A demo never submits, whatever this says. Dev and test never submit. Parsed by the shared [on/off rules](#boolean-variables). Read in production only. | [`config/runtime/delivery.exs:184`](../config/runtime/delivery.exs#L184) |
| `KILN_INDEXNOW_SWEEP_CRON` | `*/10 * * * *` | Oban cron expression for the sweep that queues a flush for each site with IndexNow URLs still waiting: after a failed submission's backoff, past the 10,000-URL cap, or queued while that site's flush was running. `false` (or any [off-spelling](#cron-variables), in any case, such as `Off` or `NO`, or blank) removes it, and waiting URLs then go only with the next publish's flush. Read in every environment; the end-to-end config turns it off. | [`config/runtime/schedules.exs:166`](../config/runtime/schedules.exs#L166) |

### read-back checks (#3951)

The console calls these **Page checks** (**Webhooks → Page checks**). A read-back check looks at a consumer's page after its webhook is acknowledged.
None runs until an admin approves a page address
([how](webhooks.md#approve-a-page-address)), so there is no variable to turn the
feature on or off.

| Variable | Default | Purpose | Where it's read |
|----------|---------|---------|-----------------|
| `KILN_READBACK_SWEEP_CRON` | `*/10 * * * *` | Oban cron expression for the sweep that picks up read-back checks nobody is looking after: one whose webhook was delivered by a node of the previous release, or whose job was lost. It makes no outbound request. `false` (or any [off-spelling](#cron-variables), in any case, such as `Off` or `NO`, or blank) removes it, and such a check then stays open; the others still run. Read in every environment; the end-to-end config turns it off. | [`config/runtime/schedules.exs:223`](../config/runtime/schedules.exs#L223) |

### smart 404 blocking (#2253)

Off by default. With it on, an address that racks up delivery 404s, or probes
bait paths such as `/wp-login.php`, is blocked for a while. What counts, what
never does and how to undo a block: [ip-blocking.md](ip-blocking.md#block-scanners-automatically).
A bad value (not a recognised on/off spelling, or an integer outside the range)
warns on stderr and keeps the default. The bait path list and the cap on
automatic rules (300 per site) are code config under
`config :kiln_cms, :scanner_blocking`, not environment variables. Read in every
environment.

| Variable | Default | Purpose | Where it's read |
|----------|---------|---------|-----------------|
| `KILN_SCANNER_BLOCKING` | `false` | Turns the guard on. Parsed by the shared [on/off rules](#boolean-variables). | [`config/runtime/delivery.exs:102`](../config/runtime/delivery.exs#L102) |
| `KILN_SCANNER_BLOCKING_THRESHOLD` | `60` | Delivery 404s from one address (an IPv6 `/64`) allowed per window; the next one blocks it. It also sizes the allowance a client gets first for 404s from requests carrying browser Fetch Metadata, so a client sending only those is blocked on 404 `2 × threshold + 1` ([how](ip-blocking.md#requests-that-carry-browser-headers)). Integer, 5 to 100000. | [`config/runtime/delivery.exs:106`](../config/runtime/delivery.exs#L106) |
| `KILN_SCANNER_BLOCKING_BAIT_THRESHOLD` | `5` | Bait-path 404s allowed per window before the block. Integer, 1 to 1000. | [`config/runtime/delivery.exs:110`](../config/runtime/delivery.exs#L110) |
| `KILN_SCANNER_BLOCKING_WINDOW_MINUTES` | `10` | Length of the fixed, clock-aligned counting window, in minutes. Integer, 1 to 1440. | [`config/runtime/delivery.exs:114`](../config/runtime/delivery.exs#L114) |
| `KILN_SCANNER_BLOCKING_BLOCK_MINUTES` | `60` | How long an automatic block lasts, in minutes; it also bounds how soon the same address can be blocked again. A request an automatic block refuses is logged but raises no `blocked_ip` alert (#2810); a rule added before that change, or by a node on an older release, keeps raising it until it expires. Integer, 1 to 10080. | [`config/runtime/delivery.exs:118`](../config/runtime/delivery.exs#L118) |

### bot budgets (#2243)

Public delivery is rate-limited per address at the `:delivery` limit (300 a
minute). A request whose `User-Agent` says it is a search engine, an AI crawler,
another bot or script, or nothing at all is refused at its own **percentage** of
that limit, on the same per-address count; browsers always get 100%. These set
the percentage for each class and are the most any site may set. The user agent
is spoofable, so a higher value is higher for anyone who claims the class, except
that a search-engine value above 100 applies only to addresses verified (by DNS,
or by the engine's published IP list) while `KILN_CRAWLER_VERIFICATION` is on.
Read in every environment except `:test`, but for `KILN_CRAWLER_RANGES_CRON`,
which is read in every environment. See [bot-budgets.md](bot-budgets.md).

| Variable | Default | Purpose | Where it's read |
|----------|---------|---------|-----------------|
| `KILN_BOT_BUDGET_SEARCH_ENGINE_PERCENT` | `200` (`100` with `KILN_CRAWLER_VERIFICATION=false`) | Search engines (`Googlebot`, `bingbot`, `DuckDuckBot`, …). The default is twice the browser limit (#2587), 600 requests a minute, but above 100 applies only to addresses verified as the engine they claim, by DNS or by the engine's published IP list (`KILN_CRAWLER_RANGES`; DuckDuckBot only by its list); an unchecked claim is held to 100, and one proven false gets `KILN_BOT_BUDGET_EMPTY_UA_PERCENT` (see `KILN_CRAWLER_VERIFICATION`). With verification off nothing is verified, so the default is 100; a value you set is then believed for every claim. Set `100` to give search engines what browsers get, as before #2587. Whole number, 1-1000; `0`, a non-number or anything above 1000 keeps the default and warns. A site may set a lower value at **Sign-in & access → Bot budgets**, never a higher one. | [`config/runtime/delivery.exs:137`](../config/runtime/delivery.exs#L137) |
| `KILN_BOT_BUDGET_AI_CRAWLER_PERCENT` | `100` | AI crawlers (`GPTBot`, `ClaudeBot`, `CCBot`, `PerplexityBot`, …). Whole number, 1-1000; `0`, a non-number or anything above 1000 keeps the default and warns. A site may set a lower value at **Sign-in & access → Bot budgets**, never a higher one. | [`config/runtime/delivery.exs:138`](../config/runtime/delivery.exs#L138) |
| `KILN_BOT_BUDGET_DECLARED_BOT_PERCENT` | `50` | Other bots and scripts: `curl`, `wget`, Go, Java and Python HTTP clients, headless browsers, link-preview fetchers, and any product name ending in `bot`, `crawler`, `spider` or `scraper`. 50 is 150 requests a minute. Raise it if a headless consumer of `/media/:id/stream` or `/media/:id/download` cannot send its own user agent. Whole number, 1-1000; `0`, a non-number or anything above 1000 keeps the default and warns. A site may set a lower value at **Sign-in & access → Bot budgets**, never a higher one. | [`config/runtime/delivery.exs:139`](../config/runtime/delivery.exs#L139) |
| `KILN_BOT_BUDGET_EMPTY_UA_PERCENT` | `20` | Requests with no `User-Agent`, or an empty one. 20 is 60 requests a minute. Whole number, 1-1000; `0`, a non-number or anything above 1000 keeps the default and warns. A site may set a lower value at **Sign-in & access → Bot budgets**, never a higher one. | [`config/runtime/delivery.exs:140`](../config/runtime/delivery.exs#L140) |
| `KILN_CRAWLER_VERIFICATION` | `true` | Checks a search-engine claim against DNS before believing it (#2254): the address's PTR name must be under the engine's domain and resolve back to the address. A claim proven false is charged as no user agent and loses the smart 404 guard's miss-threshold exemption, as does one whose reverse zone gives no answer while the node's resolver answers others (#2588), or whose PTR name is under the engine's domain but is not one of its documented crawl hosts and gets no answer in the same way (#3451); one not yet checked, or that DNS could not answer, keeps the search-engine percentage but never more than a browser gets. An address inside the claimed engine's fresh published IP list is verified with no DNS query, and DuckDuckBot is checked by its list alone (see `KILN_CRAWLER_RANGES`); with the 404 guard on, a DuckDuckBot claim no list can answer (over IPv6, or over IPv4 with no fresh list) counts toward the miss threshold once its `/64` (#3450) or IPv4 address (#3503) has sent `KILN_SCANNER_BLOCKING_THRESHOLD` of them in the window. Needs outbound DNS (PTR, A, AAAA) from each node to the resolvers in its `/etc/resolv.conf`, and, behind a proxy, `TRUSTED_PROXIES` or `CLIENT_IP_HEADER`, or no claim can be checked. `false` believes every claim for rate limiting, as before #2254, makes the 404 guard exempt the nine search-engine names by user agent (`Googlebot`, `Storebot-Google`, `bingbot`, `DuckDuckBot`, `Applebot`, `YandexBot`, `Baiduspider`, `SeznamBot`, `MojeekBot`), and turns `KILN_CRAWLER_RANGES` off with it; link-preview fetchers and Slurp stay non-exempt either way. Parsed by the shared [on/off rules](#boolean-variables); anything unrecognized keeps it on and warns. See [Verified search engines](bot-budgets.md#verified-search-engines). | [`config/runtime/delivery.exs:157`](../config/runtime/delivery.exs#L157) |
| `KILN_CRAWLER_RANGES` | `true` (`false` in dev) | Checks a search-engine claim against the engine's own published list of crawler addresses first (#2586): Google, Bing, Apple and DuckDuckGo. An address inside a fresh list (fetched in the last 24 hours) is verified with no DNS query; one outside it goes to DNS for Google, Bing and Apple. For DuckDuckBot it is charged as no user agent, so a real DuckDuckBot on an address DuckDuckGo has just added gets that budget until the next fetch; the smart 404 guard counts such a claim only once the address is still outside a list fetched at least 24 hours after the installation first saw it miss (#2852), so the lag alone does not block it. A missing or stale list decides nothing. **This is an outbound HTTPS request on a schedule**, the first a default install makes: one node fetches the four lists every 6 hours (`KILN_CRAWLER_RANGES_CRON`) from `developers.google.com`, `www.bing.com`, `search.developer.apple.com` and `duckduckgo.com`, with nothing about the instance or its visitors, and shares them with the other nodes. `false` makes no request and reads no list: claims are checked by DNS alone and DuckDuckBot is never verified, as before #2586, so with the 404 guard on its misses are tallied per IPv4 address too and can get it blocked (#3503). Off whenever `KILN_CRAWLER_VERIFICATION` is `false`. Dev sets it off so `mix phx.server` calls no vendor; `true` turns it on there. Parsed by the shared [on/off rules](#boolean-variables); anything unrecognized keeps the default and warns. See [Published IP ranges](bot-budgets.md#published-ip-ranges). | [`config/runtime/delivery.exs:170`](../config/runtime/delivery.exs#L170) |
| `KILN_CRAWLER_RANGES_CRON` | `17 */6 * * *` | Oban cron expression for the job that fetches the published crawler IP lists (#2586, `KilnCMS.CrawlerVerification.RangesWorker`). One node runs it and sends the lists to the others. A list stays fresh for 24 hours, so a schedule slower than daily lets them go stale between runs. Besides this schedule, a node with a missing or stale list queues a fetch of it about 20 seconds after boot and at its 10-minute checks; the job is unique for 10 minutes across the cluster. `false` (or any [off-spelling](#cron-variables), in any case, such as `Off` or `NO`, or blank; or an unparseable value, which warns on stderr) removes the schedule **and** those boot and stale-list fetches: no list is fetched unless you queue the job yourself, so the lists go stale within a day. To stop the lists altogether, use `KILN_CRAWLER_RANGES=false`. Read in every environment; the end-to-end config turns it off. | [`config/runtime/schedules.exs:129`](../config/runtime/schedules.exs#L129) |


### multi-tenancy (#336)

One deployment can serve many organizations, each on its own host (the isolation
model as a whole is in [multi-tenancy.md](multi-tenancy.md)). The request's
`Host` picks the org: a subdomain of `TENANT_BASE_HOST` (`acme.example.com` → org
`acme`), else an exact `custom_domain` on an org, else the default org. See
[`KilnCMSWeb.Tenant`](../lib/kiln_cms_web/tenant.ex).

| Variable | Default | Purpose | Where it's read |
|----------|---------|---------|-----------------|
| `TENANT_BASE_HOST` | `PHX_HOST` | The apex tenant subdomains are carved from. Set it only when tenant subdomains live under a different apex than the canonical URL host. | [`config/runtime/prod/web.exs:134`](../config/runtime/prod/web.exs#L134) |
| `TENANT_STRICT_HOST` | unset (auto) | Reject a request whose `Host` matches no org (404) instead of serving it the **default org**. **Unset, it is automatic (#1547): off while the deployment has one organization, on as soon as a second exists** — with no restart, and on every node. `true` forces it on. **`false` keeps it off only while there is one organization (#1662, 0.12):** once a second exists, unknown hosts are refused whatever this says — until 0.12 `false` kept the fallback with many orgs too, which served an unrecognized, possibly attacker-chosen `Host` another tenant's site. There is no switch to get that back; give each host an organization or redirect it at the proxy. With one org the fallback is harmless, and a single-host install is served through it — a bare hostname, an IP literal, `localhost`, the load balancer's health-check host. With two or more, a bare hostname, an IP literal or an attacker-supplied `Host` would be served the default site's content, branding and analytics, which is why it turns on. A node that missed the second org's create catches up within 30 seconds (#1654). If Kiln cannot count its organizations yet (it booted while the database was unreachable), auto treats the deployment as multi-org and refuses unknown hosts until the count succeeds, while an explicit `false` stays lenient — see [`KilnCMSWeb.Tenant.OrgCount`](../lib/kiln_cms_web/tenant/org_count.ex) for why. Kiln tells you three ways if `TENANT_STRICT_HOST=false` is set on a deployment with more than one org, where it is ignored: an **error** at boot, one when the *second* organization is created, and a standing notice on `/editor/system`. | [`config/runtime/prod/web.exs:147`](../config/runtime/prod/web.exs#L147) |

**What it covers.** Everything the router serves, plus LiveView mounts and all
three sockets — GraphQL (`/ws/gql`), visual editing (`/ws/bridge`) and
collaborative editing (`/ws/collab`, since #655) — each resolving its tenant
from its own connect URI and refusing rather than falling back. One thing sits
outside it, and it performs no org-scoped reads:

- **Static files**, including `/uploads` under the local storage adapter. Both
  `Plug.Static` mounts run earlier in the endpoint and halt on a match, so an
  asset URL answers on any `Host`. Keys are unguessable UUIDs, and putting
  tenant resolution ahead of static would add two DB lookups to every asset
  request; treat media URLs as host-agnostic, as they would be behind a CDN.

**What stays reachable.** Two controllers are exempt, because both are
deliberately host-independent and neither reads the ambient tenant:

- **The liveness and readiness probes** (`/up`, `/ready`), so a load balancer or
  orchestrator sending the container's IP as `Host` keeps getting a 200 —
  turning this on will not mark a healthy deployment unhealthy.
- **The payment-provider webhook** (`POST /billing/webhooks/stripe`), which
  arrives at whatever host the endpoint was registered with, is authorized by an
  HMAC over the raw body, and resolves its organization from the event payload.

The exemption keys on the controller, not on a path list, so it tracks the
router.

> **Before creating a second organization** (or setting `TENANT_STRICT_HOST=true`),
> confirm every host that must reach the app is accounted for: each org's
> subdomain or `custom_domain`, and the `PHX_HOST` apex itself (it resolves to
> the default org, and is never refused even if the database is briefly
> unreachable). Once strict matching is on, anything else gets a 404.

**404 means "no such host"; a database outage gets a 503** (#341). A host that
could not be *looked up* is a different answer from one that matches no org, and
Kiln keeps them apart:

- With strict matching **off** — a single-org install under the default or
  under `TENANT_STRICT_HOST=false` — a failed lookup falls back to the default org exactly as an
  unmatched host does. Nothing is refused in this mode, including during an
  outage, which is what lets warm content keep being served from cache without a
  database (#341): tenant resolution runs in the endpoint, *above* the cache.
- With it **on**, an unresolvable host is still refused (falling back would serve
  the default org on an unrecognized host, which is what this setting exists to
  prevent), but as a plain-text `503` with `retry-after`, not a `404`. The host
  may well exist; a 404 is what a CDN caches, an uptime monitor pages the tenant
  about, and a search engine deindexes on. The health-probe and webhook
  exemptions above apply to this refusal too.

**The refusal no longer costs a query every time** (#659). A refused request is
halted before the router, and every rate limiter lives in a router pipeline — so
turning this on originally took the path out of the `:delivery` ceiling and left
one uncached organization lookup per request, metered by nothing. Unresolvable
hosts are now cached as misses, in a cache of their own (`KilnCMS.Cache.Hosts`,
one-minute negative TTL) so that a flood of invented hosts cannot evict hot
published pages the way it would have in the shared content cache. A repeated
flood costs one lookup per distinct host per minute rather than one per request;
a flood of *distinct* hosts still costs a lookup each, which is the price of
never refusing a host that does exist. Terminate unknown hosts at the proxy if
that load matters. As a side effect, tenant resolution no longer evaporates when
an editor saves a media item — it used to live in the cache that a content bust
clears wholesale.

**What the refusal reveals.** An unknown host gets a plain-text 404; a known
host with an unmatched path gets the branded HTML 404. The two are
distinguishable, so a dictionary sweep of `<candidate>.<base host>` will
enumerate which org slugs exist, and which `custom_domain`s are configured. This
is accepted rather than fixed: making them identical means either showing
unknown hosts the branded page — the default-org leak this control exists to
prevent — or degrading every tenant's real 404 to plain text, to hide names that
are already public in DNS and in TLS certificates. If your tenant list is itself
confidential, terminate unknown hosts at the proxy, where one uniform response
covers both cases.

### white-label branding (#48)

The instance-wide branding layer, beneath each site's own editor-managed
`SiteBranding` row — a per-org row always wins, so these set the fallback every
org inherits until it overrides them. Unset vars fall through to the stock
KilnCMS defaults. All four are read only under `:prod`; for dev or test, set
`config :kiln_cms, :branding, …` in a config file. See
[`KilnCMS.Branding`](../lib/kiln_cms/branding.ex).

| Variable | Default | Purpose | Where it's read |
|----------|---------|---------|-----------------|
| `SITE_NAME` | `KilnCMS` | Instance name in the admin chrome, page titles and outbound email. Also the default provenance `signer` identity when `KilnCMS.Provenance`'s `:signer` is unset. | [`config/runtime/prod/web.exs:214`](../config/runtime/prod/web.exs#L214) |
| `BRAND_LOGO_URL` | unset | Logo shown in the admin chrome and on branded error pages. If the host differs from the site's origin it must also be in `CSP_IMG_SRC`, or the browser blocks the image. | [`config/runtime/prod/web.exs:221`](../config/runtime/prod/web.exs#L221) |
| `BRAND_FAVICON_URL` | unset | Favicon URL. Same `CSP_IMG_SRC` caveat as the logo. | [`config/runtime/prod/web.exs:228`](../config/runtime/prod/web.exs#L228) |
| `BRAND_PRIMARY_COLOR` | unset | Hex colour driving the emitted OKLCH theme tokens — `#1d4ed8` or the `#1d4` shorthand, stored in canonical long lowercase form. Anything else is **ignored with a warning** rather than interpreted, since the value feeds contrast computation. Validated at boot alongside every other variable here, so a bad value reaches `Logger` and Sentry and not just container stdout (#1089); before that it was checked only at render time, where a bare `Logger.warning` never reaches Sentry. | [`config/runtime/prod/web.exs:181`](../config/runtime/prod/web.exs#L181) |

### Unsplash (media library)

| Variable | Default | Purpose | Where it's read |
|----------|---------|---------|-----------------|
| `UNSPLASH_ACCESS_KEY` | unset | The Unsplash API **Access Key** (not the secret key, which this never needs). Setting it adds the Unsplash tab to the media library, where an editor can search and import stock photos; unset, the tab never renders and no request reaches Unsplash. Read in every environment. **Where to get it:** register an application at [unsplash.com/oauth/applications](https://unsplash.com/oauth/applications). A new app is in Demo mode (50 requests/hour) — enough to evaluate the tab, but production traffic needs Unsplash to approve the application. | [`config/runtime/console.exs:17`](../config/runtime/console.exs#L17) |

### database TLS

| Variable | Default | Purpose | Where it's read |
|----------|---------|---------|-----------------|
| `DATABASE_SSL` | `true` | Encrypt the Postgres connection. Set to an off-spelling only for a provider that genuinely cannot offer TLS — an unrecognized value keeps TLS on rather than silently downgrading to plaintext (#606). The in-app backup and the demo reset follow it: on, `pg_dump`/`psql` get `PGSSLMODE=require` (or `verify-full`, below) unless their URL sets `sslmode` or `PGSSLMODE` is already set; off, they get nothing ([backups.md](backups.md#how-the-backup-tools-choose-tls-2830)). `scripts/backup.sh` does not read it. | [`config/runtime/prod/database.exs:28`](../config/runtime/prod/database.exs#L28) |
| `DATABASE_SSL_CACERTFILE` | unset | Path to the provider's CA bundle. When set, the server cert is verified (`verify_peer`) and must name the host in `DATABASE_URL` (Postgrex's HTTPS-style hostname match; a wildcard certificate passes, an IP address or an unlisted internal name does not); unset — or blank, like every variable above — leaves the connection encrypted but `verify_none`. When set, the in-app backup and the demo reset run `pg_dump`/`psql` with `PGSSLMODE=verify-full` and this file as `PGSSLROOTCERT`, which checks the name in `BACKUP_DATABASE_URL` when that is set. libpq needs the chain up to a root: a file holding only an intermediate CA, which the app accepts, fails the backup ([backups.md](backups.md#how-the-backup-tools-choose-tls-2830)). | [`config/runtime/prod/database.exs:36`](../config/runtime/prod/database.exs#L36) |

### post-quantum key exchange (#3822)

| Variable | Default | Purpose | Where it's read |
|----------|---------|---------|-----------------|
| `KILN_CRYPTO_PROFILE` | `pq_preferred` | `pq_preferred` offers hybrid post-quantum key exchange first and falls back to classical. `pq_required` refuses classical key exchange on Postgres, the mail relays, backup destinations and webhooks, refuses plain `http://` webhooks and backups, and stops boot on a runtime that can't offer the hybrid. It also makes a form's notification mail hold only a link to its entries, unless the form is set to mail the answers ([forms.md](forms.md#choose-what-the-notification-contains)), push notifications leave out what happened, unless `KILN_PUSH_PAYLOAD=full`, and workflow and task mail holds only a link, unless `KILN_WORKFLOW_MAIL_CONTENTS=full`. Any other value stops boot. See [security-posture.md](security-posture.md#require-post-quantum-key-exchange). | [`config/runtime/prod/crypto.exs`](../config/runtime/prod/crypto.exs) |

### object storage (S3-compatible)

Opt into the S3 storage adapter by setting `S3_BUCKET`. When it is set,
`S3_PUBLIC_BASE_URL`, `AWS_ACCESS_KEY_ID`, and `AWS_SECRET_ACCESS_KEY` become
required (the latter two raise via `System.fetch_env!`). See
[`KilnCMS.Storage.S3`](../lib/kiln_cms/storage/s3.ex) for per-provider hosts,
and [`media-pipeline.md`](media-pipeline.md#production-storage-and-cdn) for the
CDN deployment guide. A site admin can give their site its own bucket at
`/editor/site-storage` (#1559); that site's new uploads then use it and none of
these. See [Per-site buckets](media-pipeline.md#per-site-buckets-1559).

| Variable | Default | Purpose | Where it's read |
|----------|---------|---------|-----------------|
| `KILN_MEDIA_ROOT` | unset | A stable directory for the **Local** adapter (#1529): public files in `<dir>/public` (served at `/uploads`), private ones in `<dir>/private` (never served). Unset, local media goes under the release's own `priv/uploads` — a path that changes with every version, so no volume can be mounted there. Set it to where a volume is mounted (`/app/media` in the image and the [one-click templates](deploy-platforms.md#media-storage)). Must be an absolute path; a relative one is ignored with a warning. Ignored when `S3_BUCKET` is set. Also the default for `MEDIA_DIR`. The app checks at boot that it can write there. | [`lib/kiln_cms/config/media_root.ex:27`](../lib/kiln_cms/config/media_root.ex#L27) |
| `S3_BUCKET` | unset | Enables the S3 adapter. Leave unset to use local storage. | [`config/runtime/prod/storage.exs:37`](../config/runtime/prod/storage.exs#L37) |
| `S3_PUBLIC_BASE_URL` | — | Public base URL objects are served from — the CDN hostname, including the bucket path if the provider's URLs carry one. **Required when `S3_BUCKET` is set** (raises otherwise). | [`config/runtime/prod/storage.exs:44`](../config/runtime/prod/storage.exs#L44) |
| `AWS_ACCESS_KEY_ID` | — | S3 access key. **Required when `S3_BUCKET` is set** (`fetch_env!`). | [`config/runtime/prod/storage.exs:70`](../config/runtime/prod/storage.exs#L70) |
| `AWS_SECRET_ACCESS_KEY` | — | S3 secret key. **Required when `S3_BUCKET` is set** (`fetch_env!`). | [`config/runtime/prod/storage.exs:71`](../config/runtime/prod/storage.exs#L71) |
| `AWS_REGION` | `us-east-1` | Region. Use `auto` for Cloudflare R2; a real region for B2/Wasabi/AWS. | [`config/runtime/prod/storage.exs:73`](../config/runtime/prod/storage.exs#L73) |
| `S3_ACL` | unset | Per-object canned ACL (e.g. `public_read`). Only needed if the bucket isn't public at the bucket level. | [`config/runtime/prod/storage.exs:51`](../config/runtime/prod/storage.exs#L51) |
| `S3_PRIVATE_BUCKET` | unset | A separate bucket for gated documents (#481) — this app's own AWS credentials read it directly, so it needs no public-read config, CDN, or public-base-URL equivalent. Without it, gating a document is refused rather than silently falling back to the public bucket. Also where API direct uploads are staged (`POST /api/media/uploads` answers 501 without it — [media-pipeline.md](media-pipeline.md#direct-uploads)). | [`config/runtime/prod/storage.exs:62`](../config/runtime/prod/storage.exs#L62) |
| `S3_ENDPOINT_HOST` | unset | Custom endpoint host for non-AWS stores (R2/B2/Wasabi/MinIO). Leave unset for AWS S3. | [`config/runtime/prod/storage.exs:79`](../config/runtime/prod/storage.exs#L79) |
| `S3_ENDPOINT_SCHEME` | `https://` | Scheme for the custom endpoint. | [`config/runtime/prod/storage.exs:87`](../config/runtime/prod/storage.exs#L87) |
| `S3_ENDPOINT_PORT` | `443` | Port for the custom endpoint. 1 to 65535; a blank value keeps `443`, and anything else unreadable keeps it and warns. | [`config/runtime/prod/storage.exs:81`](../config/runtime/prod/storage.exs#L81) |
| `S3_UPLOAD_MIN_BYTES_PER_SECOND` | `32768` | The slowest a part of a large upload (over 16 MiB, sent as 5 MiB parts, four at a time) may go before it is sent again (#2725). Each part gets its size at this rate, and at least 30 seconds, per attempt, and three attempts before the upload is aborted. It also sizes the time limit of the deferred A/V metadata strip job (`KILN_AV_STRIP_MODE=deferred`, #3680), which downloads the upload and stores the stripped copy: twice the file's size at this rate, plus the 2-minute ffmpeg deadline, plus 5 minutes, never under 10 minutes or over 2 hours (`timeout/1` in `lib/kiln_cms/media/av_strip_worker.ex`). A job queued before #3680 recorded the file's size uses the item's size cap instead, and one with neither gets 10 minutes. The default suits an uplink of about 1 Mbit/s or more; lower it on a slower one. A positive whole number; a blank value keeps the default, and anything else unreadable keeps it and warns. | [`config/runtime/prod/storage.exs:97`](../config/runtime/prod/storage.exs#L97) |

Media objects are uploaded with `Cache-Control: public, max-age=31536000,
immutable` — there is no env var for it, because storage keys are write-once
UUIDs so a URL's bytes never change. If the CDN hostname differs from the
site's origin, add it to `CSP_IMG_SRC` or the browser will block the images.

### malware scanner (ClamAV, #2263)

Kiln has files scanned by ClamAV's daemon, `clamd`. It scans the files
visitors send through a **File upload** field on a public form
([Take a file on a form](forms.md#take-a-file-on-a-form)), and nothing else
uses it. **Without a scanner no form takes a file**: an optional file field
is not shown, and a form with a required one is closed. The same holds for
a form that is not held to a human check, so file uploads need a
human-verification provider too
([`CHALLENGE_PROVIDER` and its keys](#human-verification-2249), or a site's
own keys), and the check ticked on the form
([When the site cannot take files](forms.md#when-the-site-cannot-take-files)). The
[Malware scanner](security-posture.md#malware-scanner) line on the Security
posture page says whether the daemon answers. Off unless `CLAMAV_HOST` or
`CLAMAV_SOCKET` is set. Kiln starts whether or not `clamd` answers; while it
doesn't, every file is refused and the forms stay open.

| Variable | Default | Purpose | Where it's read |
|----------|---------|---------|-----------------|
| `CLAMAV_HOST` | unset (off) | The host name or IP address of `clamd`. A name with no IPv4 address is looked up over IPv6. Set this **or** `CLAMAV_SOCKET`: with both set, neither is used, scanning stays off and Kiln warns at boot. | [`config/runtime/media.exs:105`](../config/runtime/media.exs#L105) |
| `CLAMAV_SOCKET` | unset (off) | The full path of `clamd`'s Unix socket, when it runs on the same machine, such as `/run/clamav/clamd.sock`. The user Kiln runs as needs write access to it. A relative path is refused the same way. | [`config/runtime/media.exs:106`](../config/runtime/media.exs#L106) |
| `CLAMAV_PORT` | `3310` | The TCP port, with `CLAMAV_HOST`. 1 to 65535; anything else keeps `3310` and warns. | [`config/runtime/media.exs:127`](../config/runtime/media.exs#L127) |
| `CLAMAV_TIMEOUT_MS` | `30000` | The longest one scan may take, waiting for a free slot (4 at once on each node), connecting and sending included. Past it the file is refused. 1000 to 100000; anything else keeps `30000` and warns. Keep it under `clamd`'s own `MaxScanTime`. | [`config/runtime/media.exs:133`](../config/runtime/media.exs#L133) |

**Keep `clamd` private.** It has no password and no encryption: anyone who can
reach its port can use it, and anyone on the way can read the files sent to it.
Use a Unix socket or a private network, and never publish port 3310.

**Set these in `clamd.conf`.** Kiln refuses a file for every answer but a plain
`OK`, but `clamd` also says `OK` about some files it did not finish scanning,
and Kiln can't tell. With the official Docker image, set each as an environment
variable named `CLAMD_CONF_` and the setting, as the `antivirus` profile in the
compose files does.

| Setting | Set it to | Why |
|---------|-----------|-----|
| `AlertExceedsMax` | `yes` | Off by default, `clamd` answers `OK` for a file it gave up on: too many files inside it, nested too deep, or past `MaxScanTime`. On, Kiln refuses it. |
| `AlertEncrypted` | `yes` | Off by default, an encrypted document or archive is `OK`, because `clamd` can't look inside. |
| `StreamMaxLength` | at least `6M` | A file over it is refused. The default is far above that; it matters only if you lowered it. |
| `MaxScanTime` | above `CLAMAV_TIMEOUT_MS` | The default is 120 seconds. |

### in-app backups (#484)

Read in production only, except `KILN_BACKUP_MARKER_SYNC_CRON`,
`KILN_BACKUP_SCHEDULER_CRON` and `KILN_BACKUP_HOLD_SWEEP_CRON`, which are app-only and read in every environment, and
`BACKUP_LOCAL_DESTINATION_ROOTS`, app-only and read in production and development, and
`BACKUP_S3_PRIVATE_HOSTS`, `BACKUP_SFTP_PRIVATE_HOSTS` and `BACKUP_WEBDAV_PRIVATE_HOSTS`, app-only and read in every environment. The `BACKUP_BEFORE_*` variables are app-only too: the three `BACKUP_BEFORE_MIGRATE*` and `BACKUP_BEFORE_ALLOW_FAILURE` are read by `bin/migrate` at each boot, and all of them by the server. Every other one is a variable
`scripts/backup.sh` already reads, **by the same name** — the cron path and the in-app path are two
front doors to one backup directory, and an operator who configured the script
does not configure this separately. See [backups.md](backups.md#in-app-backups-484).

The console's Backups page (`/editor/backups`, platform admins only) reads
`$BACKUP_DIR/manifest.json`, which `backup.sh all` writes, together with the
app's own backup history, so it reports on cron's backups, not only ones taken
from the app.

`BACKUP_DATABASE_URL` is read here too, with no row because no deployment
normally needs it: it is the connection string the in-app backup dumps, for a
connection Kiln cannot derive from `DATABASE_URL` or the Repo's own config (a
unix-socket repo, say). Unset, the app uses `DATABASE_URL` when it names the
database the app is connected to, else a URL rebuilt from the Repo
([`config/runtime/prod/backups.exs:114`](../config/runtime/prod/backups.exs#L114),
`KilnCMS.Backups.database_url/0`). `scripts/backup.sh` does not read it.
The [backup before release migrations](backups.md#which-database-the-pre-migrate-backup-dumps)
dumps through it only after checking, with `psql`, that it reaches the
database being migrated, so with it set the image needs `psql`, and a
replica is accepted only when the role may read `pg_control_system()`
(`GRANT pg_monitor`).
Whichever URL wins may be `ecto://`, `postgres://` or `postgresql://`; it reaches
`pg_dump` as `postgres://`, with `ssl=false` as `sslmode=disable` and Ecto's `pool_size`,
`timeout` and `idle_interval` left out; another parameter libpq doesn't know,
such as `socket_dir`, is still refused by libpq, so set this variable without
one. A `key=value` string is accepted only without a password
([backups.md](backups.md#which-database-url-the-backup-tools-accept-2719)).
The tools' TLS follows the app's (`DATABASE_SSL`, `DATABASE_SSL_CACERTFILE`)
unless this URL sets `sslmode`
([backups.md](backups.md#how-the-backup-tools-choose-tls-2830)).

**Read only by the scripts.** `scripts/backup.sh` also reads `BACKUP_PING_URL`
(a URL it `curl`s after a successful run; the app never requests it, and an in-app schedule has a [ping URL](backups.md#ping-an-outside-check-after-each-scheduled-backup) of its own), `BACKUP_TRIGGER` (the label in the
manifest, default `cron`) and `TMPDIR` (where it builds the media file lists
and records the program it is running, default `/tmp`). `scripts/restore.sh` reads `RESTORE_DATABASE_URL`,
`RESTORE_MEDIA_DIR`, `RESTORE_KEEP_ADMIN`, `RESTORE_KEEP_ACCOUNTS`,
`RESTORE_CONFIRM`, `RESTORE_REQUIRE_CHECKSUM`,
`RESTORE_ALLOW_PARTS_WITHOUT_CHECKSUM` and `RESTORE_IDENTITY_FILE` (a file
holding the age private key that decrypts `.age` backup files, #3824).
`restore.sh db` and `end-access` refuse
to run without either `RESTORE_KEEP_ADMIN` (the email of the one admin whose
account is not held after the restore) or `RESTORE_KEEP_ACCOUNTS=1` (hold
nobody, for a routine restore). None of them is read by the app; see
[backups.md](backups.md#environment-reference) for each one. Both scripts
also read the app's `BACKUP_ENCRYPTION_KEY` and `BACKUP_ENCRYPTION_KEY_FILE`
(below) to decrypt: `backup.sh verify` always, `restore.sh` when
`RESTORE_IDENTITY_FILE` is unset.

**Read by `rclone`, not by Kiln.** With `BACKUP_RCLONE_REMOTE` set, the
`rclone` the backup starts inherits the app's environment, so a named remote is
configured with `RCLONE_CONFIG_<NAME>_*` variables or an `rclone.conf` named by
`RCLONE_CONFIG`, and `RCLONE_RETRIES` changes rclone's retry count. These are
rclone's own variables ([rclone's documentation](https://rclone.org/docs/#environment-variables));
Kiln neither reads nor checks them. The name `kiln_offsite` is reserved
([backups.md](backups.md#off-site-credentials-stay-out-of-the-rclone-command-line-2690)).

| Variable | Default | Purpose | Where it's read |
|----------|---------|---------|-----------------|
| `BACKUP_ENABLED` | `true` | Set to an off-spelling to disable the **in-app** backup path — the console explains why and the button is disabled. Cron backups on the host are unaffected, which is the point: turning off the button is not turning off backups. Parsed by the shared [on/off rules](#boolean-variables). | [`config/runtime/prod/backups.exs:61`](../config/runtime/prod/backups.exs#L61) |
| `BACKUP_DIR` | `/var/backups/kiln` | Where backups land, for both paths. Put it on storage that survives a redeploy: the directory carries a random id in `.kiln-dir-id`, written by the first in-app backup, and retention on a destination deletes only the backups an in-app backup of that id sent, or of a directory a platform admin adopted ([backups.md](backups.md#retention-on-a-destination)). A container whose `BACKUP_DIR` is replaced gets a new id, and the backups its earlier containers sent stop being pruned until their ids are adopted. The [backup each boot takes before migrating](backups.md#backups-before-risky-operations-2228) is written here only, so on a container's own disk it is lost at the next restart (the boot warns). | [`config/runtime/prod/backups.exs:62`](../config/runtime/prod/backups.exs#L62) |
| `BACKUP_KEEP_DAYS` | `14` | Local retention in days, enforced by both paths: the age at which a local backup may be deleted, counted as `find -mtime +N` does. Recovery points, backups in flight and the newest good backup of each component are kept past it ([backups.md](backups.md#what-retention-deletes-and-what-it-keeps)), and an in-app schedule's own keep settings (keep the newest N, keep for a number of days) may keep its backups longer or shorter ([per schedule](backups.md#set-how-long-a-schedule-keeps-its-backups)). Both read it by the same rule: a whole number of days from 1 to 2147483647 (blank is the default, silently). Anything else, `0`, `14d` or `7 days` included, keeps 14 and warns, in the app at boot and in `scripts/backup.sh all`/`prune` on stderr (the script used the value unchecked before #2727, so `14d` pruned nothing on Linux and `0` pruned all but the last day) — read literally, `0` would delete the backup it had just taken. | [`config/runtime/prod/backups.exs:63`](../config/runtime/prod/backups.exs#L63) |
| `BACKUP_STALE_AFTER_HOURS` | `36` | How old the newest backup may be before the console warns and the overview shows a red strip. Deliberately longer than a daily cadence: a warning that fires because a nightly job ran at 03:20 instead of 03:17 is one an admin learns to ignore. An in-app schedule that is known to run replaces it for the components it covers (its interval plus half, at least 6 hours, so a weekly schedule gives 252), and when host cron also backed a component up in the last eight days the lower of the two applies ([How a schedule sets the alarm threshold](backups.md#how-a-schedule-sets-the-alarm-threshold)). | [`config/runtime/prod/backups.exs:64`](../config/runtime/prod/backups.exs#L64) |
| `BACKUP_MEDIA_PART_MB` | `400` | Target ceiling, in MB, on the input size of one media archive part (`kiln-media-<stamp>.partNN.tar.gz`), for the in-app path and `scripts/backup.sh` alike. Accepted range 16 to 10240; a value outside it, or not a whole number, keeps the default and warns (a boot warning in the app, a stderr line from the script) — it is refused, not clamped or interpreted. There is no off switch: splitting is always on. A target, not an exact size: a part closes when the next file would pass it, and one file larger than the cap becomes its own part. | [`config/runtime/prod/backups.exs:87`](../config/runtime/prod/backups.exs#L87) |
| `BACKUP_MEDIA_EXCLUDE` | unset (nothing excluded) | Comma-separated glob patterns, matched against each file's path relative to the media directory, that the media archive leaves out, in the app and in `scripts/backup.sh` (for example `tmp/**,cache/**`). A pattern without `/` matches a name at any depth; one ending in `/` matches nothing. Blank entries are ignored; unset or blank turns exclusions off. | [`config/runtime/prod/backups.exs:116`](../config/runtime/prod/backups.exs#L116) |
| `BACKUP_LOCK_WAIT_SECONDS` | `600` | How long, in seconds, `pg_dump` waits for each table lock before it gives up (`--lock-wait-timeout`, #2844), in the app's backup, its demo golden capture and `scripts/backup.sh` alike. Without it a dump behind a migration's or `VACUUM FULL`'s lock waits as long as the lock is held. A whole number from 1 to 3600 (below the backup step's 2-hour job timeout); anything else, `0` included (pg_dump reads it as "wait forever"), keeps 600 and warns, at boot in the app and on stderr from the script. It bounds each `LOCK TABLE` separately, so a dump blocked on several tables can wait several times over. The run or failure manifest then reads "pg_dump waited longer than BACKUP_LOCK_WAIT_SECONDS (N s) for a table lock" ([backups.md](backups.md#when-pg_dump-waits-for-a-table-lock-2844)). | [`config/runtime/prod/backups.exs:103`](../config/runtime/prod/backups.exs#L103) |
| `BACKUP_FREE_SPACE_CHECK` | `true` | Whether a backup checks the free space before it writes, in the app and in `scripts/backup.sh` (#2423): before the dump, against the newest earlier dump's size, and before the media, against the parts' uncompressed input size, each plus 10% and a 256 MB margin. With backup encryption on, the dump's figure is doubled and the media's grows by its largest part. Too little room fails the run at once, naming the free space and what was needed. The media estimate is an upper bound (TIFF, BMP, SVG, uncompressed audio and sparse files shrink in a `tar.gz`), so set `false` when a library that fits is refused, or when `df` misreports the disk. `false`/`0`/`no`/`off` turns it off; anything else unrecognized keeps it on and warns. A `df` that can't be read never refuses ([backups.md](backups.md#media-backups-in-parts-2218)). | [`config/runtime/prod/backups.exs:218`](../config/runtime/prod/backups.exs#L218) |
| `BACKUP_BEFORE_MIGRATE` | `true` | Whether `bin/migrate` takes a database backup into `BACKUP_DIR` before the release migrations at each boot, when any is pending (#2228). The dump is pinned by a `.keep` marker until they succeed, and a backup that fails stops the boot (exit 1) before any migration runs. `false` turns it off: the setting for an installation that backs its database up another way, or a script that migrates a copy (a staging clone). `BACKUP_ENABLED=false` turns it off too. Parsed by the shared [on/off rules](#boolean-variables) ([backups.md](backups.md#backups-before-risky-operations-2228)). | [`config/runtime/prod/backups.exs:235`](../config/runtime/prod/backups.exs#L235) |
| `BACKUP_BEFORE_MIGRATE_REUSE_MINUTES` | `10` | A verified dump that finished at most this many minutes before the boot is used instead of a new pre-migrate dump, so `bin/backup run --components db --wait` right before a deploy spares the boot its own. Counted from the dump's finish, not its stamp. A whole number from 0 to 1440; `0` always takes a new one; anything else keeps 10 and warns ([backups.md](backups.md#take-the-backup-yourself-right-before-a-deploy)). | [`config/runtime/prod/backups.exs:236`](../config/runtime/prod/backups.exs#L236) |
| `BACKUP_BEFORE_MIGRATE_TIMEOUT_MINUTES` | `60` | How long the pre-migrate dump, its `pg_restore --list` check and, with backup encryption on, its encryption may take together, and, separately, how long a boot waits for another server's pre-migrate backup. A dump still running at the limit is stopped, which is a failure. Also how recent a restart's status file must be for its backup to be reused. A whole number from 1 to 1440; anything else keeps 60 and warns. | [`config/runtime/prod/backups.exs:237`](../config/runtime/prod/backups.exs#L237) |
| `BACKUP_BEFORE_ALLOW_FAILURE` | unset (a failed backup blocks) | Comma-separated operations whose failed backup does not stop them: `migrate`, `empty_trash`, `delete_form`, or `all` (case-insensitive). `empty_trash` and `delete_form` cover the editor's Empty trash and deleting a form that has submissions (what they let through is in [backups.md](backups.md#what-the-override-lets-through)). The backup is still tried; each boot says the override is set, and the security posture check `core.pre_operation_backups` shows Review while it is. One unknown name refuses the whole value with a boot warning, so nothing is overridden; it never reads as `all` ([backups.md](backups.md#skipped-failed-or-let-through)). | [`config/runtime/prod/backups.exs:247`](../config/runtime/prod/backups.exs#L247) |
| `BACKUP_BEFORE_EMPTY_TRASH` | `true` | Whether the editor's **Empty trash** takes a database backup first and holds it until the trash is emptied; a failed backup leaves the trash as it is. `false` (also `0`, `no`, `off`) empties it at once with a warning. An unrecognized value keeps it on and warns ([backups.md](backups.md#backups-before-an-editor-operation)). | [`config/runtime/prod/backups.exs:241`](../config/runtime/prod/backups.exs#L241) |
| `BACKUP_BEFORE_EMPTY_TRASH_REUSE_MINUTES` | `10` | A verified in-app backup that finished at most this many minutes ago is held for Empty trash instead of a new one. A whole number from 0 to 1440 (`0` always takes a new one); anything else keeps 10 and warns. | [`config/runtime/prod/backups.exs:242`](../config/runtime/prod/backups.exs#L242) |
| `BACKUP_BEFORE_DELETE_FORM` | `true` | As `BACKUP_BEFORE_EMPTY_TRASH`, for deleting a form that has submissions (a form with none is deleted at once either way). While its backup is taken the form is closed to new submissions. | [`config/runtime/prod/backups.exs:243`](../config/runtime/prod/backups.exs#L243) |
| `BACKUP_BEFORE_DELETE_FORM_REUSE_MINUTES` | `10` | As `BACKUP_BEFORE_EMPTY_TRASH_REUSE_MINUTES`, for deleting a form. | [`config/runtime/prod/backups.exs:244`](../config/runtime/prod/backups.exs#L244) |
| `BACKUP_RCLONE_REMOTE` | unset (no off-site copy) | rclone remote that each new backup is copied to, for example `r2:kiln-backups`, for the in-app path and `scripts/backup.sh` alike. Each file is re-hashed right before its own `rclone copy`; a file that changed since it verified is refused, and a refused or failed copy fails the run. The exception is an in-app backup that also reached a destination added on the Backups page's Destinations tab: a failed copy here then makes it partly off-site rather than failed ([backups.md](backups.md#when-a-backup-reaches-only-some-destinations)). Those destinations are sent to after this one, never instead of it. The app prunes this remote only with `BACKUP_RCLONE_REMOTE_PRUNE` on. rclone's own retries apply (`RCLONE_RETRIES`, default 3). The official image ships `rclone`; on an image without it, this set fails every in-app backup at its off-site step, and the Backups page says so ahead of time. Configure a named remote with `RCLONE_CONFIG_<NAME>_*` variables or a mounted file named by `RCLONE_CONFIG` (the app runs as `nobody`, which has no home directory), preferably to a connection-string remote. A connection string's parameters (`:s3,access_key_id=…,secret_access_key=…:bucket`) are passed to `rclone` as `RCLONE_CONFIG_*` environment variables, not as an argument ([backups.md](backups.md#off-site-credentials-stay-out-of-the-rclone-command-line-2690)). See [backups.md](backups.md#when-an-off-site-copy-is-refused). | [`config/runtime/prod/backups.exs:140`](../config/runtime/prod/backups.exs#L140) |
| `BACKUP_RCLONE_REMOTE_PRUNE` | `false` | Opt-in pruning of `BACKUP_RCLONE_REMOTE` by in-app backups (#2950). On, each in-app backup prunes the remote right after copying to it, by the same keep rules as `BACKUP_DIR`, and deletes only backups that an in-app backup of this server's backup directory sent there (never one `scripts/backup.sh` copied, or another server's). It is skipped while any stored destination, enabled or not, overlaps the remote, is an S3, SFTP or WebDAV destination, or is a plugin's. App-only: `scripts/backup.sh` never reads it and never prunes the remote, so it does nothing on a cron-only install. Parsed by the shared [on/off rules](#boolean-variables) ([backups.md](backups.md#pruning-backup_rclone_remote)). | [`config/runtime/prod/backups.exs:152`](../config/runtime/prod/backups.exs#L152) |
| `BACKUP_ENCRYPTION_RECIPIENT` | unset (no recipient) | One or more [age](https://age-encryption.org) post-quantum recipients (`age1pq1…`, from `age-keygen -pq` then `age-keygen -y`), separated by commas, spaces or lines, that every new backup is encrypted to (#2224, #3824, ADR 0112): the in-app dump and media parts, the pre-migrate dump, and `scripts/backup.sh db`, `media` and `all`, as `<name>.age` files whose checksums are of the encrypted bytes. Unset (with `BACKUP_ENCRYPTION_KEY` unset too), backups are plaintext as before. Turn it on only once every node runs 1.18 or later: an older node ignores it and writes the backups it starts or resumes in plaintext. It refuses the steps of a backup a newer node started encrypted ([backups.md](backups.md#before-you-turn-encryption-on)). Alone it is *recipient mode*: the server can encrypt but never decrypt. Beside `BACKUP_ENCRYPTION_KEY`, an extra recipient (an offline key) that every backup also goes to. At most 16 keys in all, counted once each with the key's own in key mode. A value that is not a valid recipient, more than 16 keys, or a node whose `:crypto` has no ML-KEM-768, **stops the boot** instead of warning: the default is no encryption, and falling back to it would write plaintext. The error names the variable, never the value. `scripts/backup.sh` reads it with the same rules, and with it set needs `age` 1.3 or later and `age-keygen` on the host; it refuses a value it can't use before it dumps anything ([backups.md](backups.md#encrypting-backups)). | [`lib/kiln_cms/backups/crypt/config.ex:50`](../lib/kiln_cms/backups/crypt/config.ex#L50) |
| `BACKUP_ENCRYPTION_RECIPIENT_FILE` | unset | A file holding `BACKUP_ENCRYPTION_RECIPIENT`'s value (an age recipients file: one per line, `#` comments). Set this or `BACKUP_ENCRYPTION_RECIPIENT`, not both; both stops the boot and fails `scripts/backup.sh db`, `media` and `all`. | [`lib/kiln_cms/backups/crypt/config.ex:51`](../lib/kiln_cms/backups/crypt/config.ex#L51) |
| `BACKUP_ENCRYPTION_KEY` | unset (no key) | An [age](https://age-encryption.org) post-quantum identity (`AGE-SECRET-KEY-PQ-1…`, from `age-keygen -pq`), the key that every new backup is encrypted to, beside any `BACKUP_ENCRYPTION_RECIPIENT`, and that decrypts them (#2224, #3824, ADR 0112): *key mode*, so the server can also verify and restore. `scripts/backup.sh db`, `media` and `all` encrypt to it too, deriving its recipient with `age-keygen -y` from the key on its standard input. The app keeps only where the key is and its public fingerprint, and reads the key again when it needs it: `bin/backup verify` and `bin/backup preflight` decrypt an encrypted backup with it when no `--identity-file` is given, in memory, without `age` ([backups.md](backups.md#check-an-encrypted-backup-before-you-restore-it)). Since `bin/backup` starts a VM of its own, it reads this variable from the environment it runs in. The host scripts read it too: `scripts/backup.sh verify` decrypts the newest `.age` dump and media parts with it and lists them, and `scripts/restore.sh` decrypts with it when `RESTORE_IDENTITY_FILE` is unset; both need `age` 1.3 or later on the host ([backups.md](backups.md#encrypted-backup-files)). **Losing this key loses every backup encrypted to it**: keep a copy off the server, or add an offline recipient in `BACKUP_ENCRYPTION_RECIPIENT`. A server holding the key can read its own old backups if it is compromised; recipient mode alone cannot. Same boot refusals and upgrade order as `BACKUP_ENCRYPTION_RECIPIENT` ([backups.md](backups.md#encrypting-backups)). | [`lib/kiln_cms/backups/crypt/config.ex:52`](../lib/kiln_cms/backups/crypt/config.ex#L52) |
| `BACKUP_ENCRYPTION_KEY_FILE` | unset | A file holding the key, for example the file `age-keygen -pq -o` wrote (its `#` comment lines are skipped). Preferred to `BACKUP_ENCRYPTION_KEY`: the key stays out of the process environment. Used by `bin/backup verify` and `bin/backup preflight` like `BACKUP_ENCRYPTION_KEY`. Set this or `BACKUP_ENCRYPTION_KEY`, not both: the app refuses to boot, `scripts/backup.sh` fails (`db`, `media`, `all` and `verify`), and `scripts/restore.sh` refuses an encrypted file unless `RESTORE_IDENTITY_FILE` is set. | [`lib/kiln_cms/backups/crypt/config.ex:53`](../lib/kiln_cms/backups/crypt/config.ex#L53) |
| `BACKUP_LOCAL_DESTINATION_ROOTS` | unset (no Local destinations) | Comma-separated absolute directories that an in-app backup destination of the kind **Directory on this server** may be in, for example `/mnt/nas/kiln,/mnt/disk2/kiln-backups` (#2220). A platform admin picks the directory on the Backups page's Destinations tab; it must be one of these or inside one, have no symbolic link in its path, and stay clear of `BACKUP_DIR`, `MEDIA_DIR`, `priv/static` and the uploads directories, checked again on every node at every write. Blank entries are ignored. One entry that is not absolute or has a `..` segment drops the whole list with a boot warning, rather than keeping the rest: a typo must not change where a database dump may be written. Unset or blank, Local destinations are not offered, and each backup records a stored one as failed. Set it, and mount the directories, on every node. App-only (`scripts/backup.sh` never sends to these destinations), and read in development too ([backups.md](backups.md#let-backups-be-written-to-a-directory-on-this-server)). | [`config/runtime/prod/backups.exs:194`](../config/runtime/prod/backups.exs#L194) |
| `BACKUP_S3_PRIVATE_HOSTS` | unset (none) | Comma-separated exact host names (or IP literals) an in-app backup destination of the kind **S3-compatible storage** may reach on a private or loopback address, or over `http://`, for example `minio.lan,garage.internal` (#2221). The name to list is the one requests connect to: the endpoint's host with **Path style** ticked, or `<bucket>.<host>` without it; listing a host opens none of its subdomains. Any other endpoint must be `https://` and resolve only to public addresses, checked when the destination is saved and again before every request, which connects to the address checked. No listing opens a link-local or cloud-metadata address (`169.254.0.0/16`, `fe80::/10`, `fd00:ec2::254`) or a metadata host name. Entries with a scheme, port or path are ignored. App-only (`scripts/backup.sh` never sends to these destinations), and read in every environment ([backups.md](backups.md#reach-a-store-on-your-own-network)). | [`config/runtime.exs:242`](../config/runtime.exs#L242) |
| `BACKUP_SFTP_PRIVATE_HOSTS` | unset (none) | Comma-separated exact host names (or IP literals) an in-app backup destination of the kind **SFTP server** may reach on a private or loopback address, for example `nas.lan,10.0.0.5` (#2222). Its own list: a host in `BACKUP_S3_PRIVATE_HOSTS` is not open to SFTP. Any other host must resolve only to public addresses, checked when the destination is saved and again before every connection, which goes to the address checked. No listing opens a link-local or cloud-metadata address (`169.254.0.0/16`, `fe80::/10`, `fd00:ec2::254`) or a metadata host name. Entries with a scheme, port or path are ignored. App-only (`scripts/backup.sh` never sends to these destinations), and read in every environment ([backups.md](backups.md#reach-an-sftp-server-on-your-own-network)). | [`config/runtime.exs:252`](../config/runtime.exs#L252) |
| `BACKUP_WEBDAV_PRIVATE_HOSTS` | unset (none) | Comma-separated exact host names (or IP literals) an in-app backup destination of the kind **WebDAV server** may reach on a private or loopback address, for example `nas.lan,10.0.0.5` (part of #2222). Its own list: a host in `BACKUP_S3_PRIVATE_HOSTS` or `BACKUP_SFTP_PRIVATE_HOSTS` is not open to WebDAV. It never allows `http://`: a WebDAV destination signs in with Basic auth, so its URL is `https://` whatever is listed, and the certificate must verify. Any other host must resolve only to public addresses, checked when the destination is saved and again before every request, which connects to the address checked. No listing opens a link-local or cloud-metadata address (`169.254.0.0/16`, `fe80::/10`, `fd00:ec2::254`) or a metadata host name. Entries with a scheme, port or path are ignored. App-only (`scripts/backup.sh` never sends to these destinations), and read in every environment ([backups.md](backups.md#reach-a-webdav-server-on-your-own-network)). | [`config/runtime.exs:262`](../config/runtime.exs#L262) |
| `MEDIA_DIR` | `KILN_MEDIA_ROOT`, else unset | Uploads root to archive — **Local storage adapter only**. Leave unset on S3/R2, where the bucket is backed up provider-side: tarring a directory that doesn't hold the media produces an archive that looks like a media backup and restores nothing. When `KILN_MEDIA_ROOT` is set (and `S3_BUCKET` is not), it is the default here and in `scripts/backup.sh`, so a volume-backed deployment states the path once. | [`config/runtime/prod/backups.exs:183`](../config/runtime/prod/backups.exs#L183) |
| `KILN_BACKUP_MARKER_SYNC_CRON` | `*/15 * * * *` | Oban cron expression for the job that moves the [last-good markers](backups.md#the-last-good-marker) (`kiln-<stamp>.good`) to the newest verified backup, so `backup.sh prune` keeps it on a deployment that backs up with host cron only (#2554), and the [hold markers](backups.md#the-hold-markers) (`kiln-<stamp>.hold`) to the backups the in-app schedules' keep settings hold (#2219). A schedule create, change or delete also queues one run, unless this is off. Each run imports cron's backups into History, then moves the markers under the backup lock; it writes nothing while an in-app backup runs, which moves them itself. It needs the app to see the same `BACKUP_DIR` as cron, and does nothing on a node with no backup directory. While it is scheduled, each node's backup heartbeat gives a `BACKUP_DIR` that already holds backups (a `db/` or `media/` subdirectory) its `.kiln-dir-id`, so a cluster with a directory per host has every directory synced (#2789); the app must be able to write the directory. Unlike the rows above, it is read in every environment, and `BACKUP_ENABLED=false` does not stop it. `false` (or any [off-spelling](#cron-variables), in any case, such as `Off` or `NO`, or blank; or an unparseable value, which warns on stderr) leaves it unscheduled, and then `backup.sh prune` keeps only the newest complete set unless an in-app backup writes the marker, hold markers move only when an in-app backup succeeds or prunes, and no heartbeat creates a `.kiln-dir-id` (only an in-app backup does). | [`config/runtime/schedules.exs:109`](../config/runtime/schedules.exs#L109) |
| `KILN_BACKUP_SCHEDULER_CRON` | `* * * * *` | Oban cron expression for the job that runs the in-app [backup schedules](backups.md#schedule-backups-in-the-app) (part of #2219, `KilnCMS.Backups.Scheduler`). Each run reads the enabled schedules and asks for one backup covering every schedule whose window is due; a window fires once however many nodes run the job. A window is the schedule's own occurrence, not this job's, so a coarser cadence such as `*/5 * * * *` only makes a backup start up to that much later, as long as it is no coarser than the shortest schedule's interval (only the latest due window fires, so a cadence coarser than a two-hourly schedule skips windows); every minute leaves about 10 000 completed job rows in a week (Oban prunes them after 7 days). Read in every environment. `BACKUP_ENABLED=false` does not remove it: each due window is then refused and the Backups page says why. `false` (or any [off-spelling](#cron-variables), in any case, such as `Off` or `NO`, or blank; or an unparseable value, which warns on stderr) leaves it unscheduled, and then no schedule runs. A value naming no real date, such as `0 0 31 2 *` (31 February), never runs either: Oban 2.24 refuses it as unparseable. The Backups page and its Schedule tab tell an unparseable or never-matching value apart from `false`. | [`config/runtime/schedules.exs:118`](../config/runtime/schedules.exs#L118) |
| `KILN_BACKUP_HOLD_SWEEP_CRON` | `*/5 * * * *` | Oban cron expression for the job that moves along [backups held before an editor operation](backups.md#when-a-hold-keeps-a-backup) (#2228, `KilnCMS.Backups.OperationHoldSweepWorker`): one whose backup is ready, failed or never came, one never claimed (it ends after an hour), one whose claim stopped (after an hour), one whose operation has run for 24 hours, and, at once, one whose job a deploy or its time limit killed mid-operation (marked `swept:killed`, #3840). The last three become releasable by a platform admin. After the holds it reopens a form whose delete job was killed before the delete started (#3840). It never releases a hold or asks for a backup. Holds are started by the editor's **Empty trash** and by deleting a form that has submissions. Read in every environment, and `BACKUP_ENABLED=false` does not stop it. `false` (or any other off-spelling, in any case, or blank; an unparseable value warns on stderr) leaves it unscheduled, and then an unclaimed hold keeps its backup, one whose claim or operation stopped never becomes releasable, and a form whose delete job was killed stays closed. | [`config/runtime/schedules.exs:157`](../config/runtime/schedules.exs#L157) |

> **The runtime image needs `pg_dump`.** It installs `postgresql-client-18`,
> and the **major version must be at least your Postgres server's** —
> `pg_dump` refuses to run against a newer server but dumps any older one, so
> 18 covers every server up to Postgres 18. Bump the pin in the `Dockerfile`
> before moving a deployment to a newer server. Where the tools are absent, the console says so rather than
> failing at the point of use.

### SSO (OpenID Connect, #331)

Only read when SSO was compiled in (`config :kiln_cms, :sso_oidc, enabled:
true` — see docs/sso.md). The first four are then required for the flow to
work; `OIDC_LABEL`, `OIDC_ID_TOKEN_ALG` and `OIDC_MFA_MAX_AGE` are optional.

**Where to get them.** Register a confidential (server-side web) application at
your identity provider — Entra ID, Okta, Keycloak, Auth0, Google Workspace, any
OIDC-conformant IdP. It issues the client id and secret; you hand it
`OIDC_REDIRECT_URI` as the permitted callback. Kiln authenticates with
`client_secret_basic`, so the IdP must allow that token-endpoint auth method.
`OIDC_ISSUER` is the provider's base URL — whatever serves
`<issuer>/.well-known/openid-configuration` — and discovery supplies the rest,
so there are no other endpoints to copy across.

| Variable | Purpose | Where it's read |
|----------|---------|-----------------|
| `OIDC_CLIENT_ID` | Client id registered at the IdP | `config/runtime.exs` |
| `OIDC_CLIENT_SECRET` | Client secret (`client_secret_basic`) | `config/runtime.exs` |
| `OIDC_ISSUER` | Provider base URL (OIDC discovery) | `config/runtime.exs` |
| `OIDC_REDIRECT_URI` | This site's callback base, e.g. `https://cms.example.com/auth` | `config/runtime.exs` |
| `OIDC_LABEL` | The provider's name on the sign-in page's button: "Sign in with *label*". Unset or blank: "Sign in with single sign-on" | `config/runtime.exs` |
| `OIDC_ID_TOKEN_ALG` | The one algorithm the provider's ID tokens must be signed with: `RS256` (unset or blank) or `ML-DSA-65`, spelled exactly so. A token signed with the other is refused. Any other value stops the boot, and `bin/kiln_cms eval` commands too. `ML-DSA-65` needs an OTP compiled against OpenSSL 3.5 or later, as the official image is; without it the application refuses to start. Change it together with the provider: see [sso.md](sso.md#accept-id-tokens-signed-with-ml-dsa-65). A site's own provider is always `RS256` | [`config/runtime/prod/sso.exs:31`](../config/runtime/prod/sso.exs#L31) |
| `OIDC_MFA_MAX_AGE` | Off when unset or blank. Whole seconds, 1 to 86400: how long a second step at the provider counts in place of Kiln's own code. A sign-in whose ID token has `mfa` in `amr` and an `auth_time` no older than this isn't asked for Kiln's code (ADR 0125). `43200` is 12 hours. Any other value (`0`, `12h`, `86401`) stops the boot, and `bin/kiln_cms eval` commands too. Read at start-up: a restart, never a rebuild, turns it on or off. See [A second step at the provider](sso.md#a-second-step-at-the-provider). | [`config/runtime/prod/sso.exs:32`](../config/runtime/prod/sso.exs#L32) |

### outbound email

With none of these set, production uses the dev-only in-memory adapter: the
app runs, but every delivery job fails in Oban and no email leaves. Opt into
real delivery with `MAIL_MODE` (or, for back-compat, just `SMTP_HOST`, which
implies `MAIL_MODE=smtp`). Direct mode is configured and verified from
`/editor/mail` — see the operator guide
[`docs/direct-email-delivery.md`](direct-email-delivery.md) for the DNS
requirements (SPF/DKIM/DMARC/PTR) and the big caveat: many cloud hosts block
outbound port 25.

These variables set the **deployment's** relay. A site admin can send their
site's mail through their own SMTP relay and From address instead, from
`/editor/site-mail` (#1322), with no redeploy. That covers newsletters, form
mail, notifications and automation emails. The relay set here stays in use for
account mail (sign-in links, password resets), and for every site that hasn't
set its own. A site's relay host may not be a private address. An internal
relay belongs here, where the operator sets it.

| Variable | Default | Purpose | Where it's read |
|----------|---------|---------|-----------------|
| `MAIL_MODE` | unset | `smtp` = relay through an SMTP server; `direct` = deliver straight to each recipient domain's MX hosts (built-in MTA, no relay). Anything else raises at boot. | [`config/runtime/prod/mailer.exs:67`](../config/runtime/prod/mailer.exs#L67) |
| `MAIL_FROM_EMAIL` | unset | From address for all outbound mail. **Required when `MAIL_MODE=direct`** (raises otherwise) — its domain is the sending/DKIM domain. | [`config/runtime/prod/mailer.exs:130`](../config/runtime/prod/mailer.exs#L130) |
| `MAIL_FROM_NAME` | `KilnCMS` | Display name for the From address. | [`config/runtime/prod/mailer.exs:166`](../config/runtime/prod/mailer.exs#L166) |
| `SMTP_HOST` | unset | Relay host. **Required when `MAIL_MODE=smtp`**; setting it without `MAIL_MODE` also selects smtp mode. | [`config/runtime/prod/mailer.exs:68`](../config/runtime/prod/mailer.exs#L68) |
| `SMTP_PORT` | `587` | Relay port. 587 (STARTTLS) is the right default, and 25 belongs to `MAIL_MODE=direct`. **465 will not work**: that port expects implicit TLS from the first byte, and the adapter is configured for STARTTLS only (`tls:`, never gen_smtp's `ssl:`) with no environment variable to change it — a relay that offers both ports should be pointed at 587. 1 to 65535; a blank value keeps `587`, and anything else unreadable keeps it and warns. | [`config/runtime/prod/mailer.exs:109`](../config/runtime/prod/mailer.exs#L109) |
| `SMTP_USERNAME` | unset | Relay username (`auth: :always`). **From the relay provider's dashboard** — providers name the pair differently: Postmark issues one Server API Token used as *both* username and password; SES issues dedicated SMTP credentials, which are **not** your AWS access keys; Gmail requires an App Password rather than the account password. | [`config/runtime/prod/mailer.exs:118`](../config/runtime/prod/mailer.exs#L118) |
| `SMTP_PASSWORD` | unset | Relay password; see `SMTP_USERNAME` for where it comes from. | [`config/runtime/prod/mailer.exs:119`](../config/runtime/prod/mailer.exs#L119) |
| `SMTP_TLS` | `true` | STARTTLS to the relay. Set to an off-spelling only for a local dev/test relay. A relay that leaves out TLS 1.3's optional middlebox-compatibility message (Exim built with GnuTLS, the stock Debian and Ubuntu package) works without any setting. | [`config/runtime/prod/mailer.exs:120`](../config/runtime/prod/mailer.exs#L120) |
| `SMTP_TLS_VERIFY` | `true` | Verify the relay's certificate against [CAStore](https://hex.pm/packages/castore)'s bundle, with SNI. Set to an off-spelling for a relay with a self-signed or mismatched certificate: the connection stays encrypted but the peer is not verified (`verify_none`). | [`config/runtime/prod/mailer.exs:94`](../config/runtime/prod/mailer.exs#L94) |
| `MAIL_HELO_HOST` | `PHX_HOST` | Direct mode only: HELO/EHLO hostname. Deliverability requires the sending IP's PTR record to resolve to this name. | [`config/runtime/prod/mailer.exs:142`](../config/runtime/prod/mailer.exs#L142) |
| `DKIM_PRIVATE_KEY` | unset | Direct mode's DKIM signing key (PKCS#1 RSA PEM, same shape as the provenance key). **Most deployments should not set this**: `/editor/mail` generates the keypair, picks a selector, prints the TXT record to publish and then verifies it against DNS alongside SPF, DMARC, PTR and outbound port 25. This variable exists for a deployment whose policy forbids a private key in the database — select the env provider on that page (it falls back to this variable name when none is given, [`KilnCMS.Keys.Providers.Env`](../lib/kiln_cms/keys/providers/env.ex#L4)) and supply the PEM yourself, because that provider is read-only and the Generate button can no longer help. A blank value counts as unset. Being a multi-line PEM, it takes the same forms as `KILN_PROVENANCE_PRIVATE_KEY` — an escaped one-line double-quoted value (literal `\n`, unescaped on read, #609), a true multi-line double-quoted value, or the file provider. Generate with `openssl genrsa -traditional -out kiln-dkim.pem 2048`, and stay at 2048 bits — a 4096-bit public half overflows the 255-byte TXT string limit. See [direct-email-delivery.md](direct-email-delivery.md). | [`KilnCMS.Keys.Providers.Env`](../lib/kiln_cms/keys/providers/env.ex) |

### what workflow and task mail says

`KILN_WORKFLOW_MAIL_CONTENTS` decides how much Kiln's mail to your own team
says. It covers review requests, published and changes-requested notices,
comments, resolved threads, mentions, task assignments and the daily task
digest.

- **`full`**: the document's title (in the subject too), the name of whoever
  acted, the start of the comment or the task's note, and a link to the
  document on its site's own host. In English.
- **`minimal`**: the subject "New notification in Kiln" and a link to the
  reader's inbox, the same for every event. The digest says "You have open
  tasks in Kiln" and links to the task list. In the installation's default
  language.

Under `minimal`, a reader can't tell a review request from a comment until they
open Kiln, and a mail app may group the messages, because their subjects are the
same. The link's host still shows which site it is about. An author who has been
removed from a site still gets mail about their own content there, but can't
open that site's inbox
([#3048](https://github.com/The-Verscienta/kiln_cms/issues/3048)).

Automation rules' email is separate, and this setting doesn't change it
([what it can hold](post-quantum.md#running-kiln-for-health-data)). Form mail
has a setting on [each form](forms.md#choose-what-the-notification-contains).

| Variable | Default | Purpose | Where it's read |
|----------|---------|---------|-----------------|
| `KILN_WORKFLOW_MAIL_CONTENTS` | `minimal` under `KILN_CRYPTO_PROFILE=pq_required`, else `full` | How much workflow and task mail says: `full` or `minimal`, above. Read when a mail is sent, so queued mail follows it. Any other value stops boot. | [`config/runtime/notifications.exs`](../config/runtime/notifications.exs) |

### mail a visitor can make Kiln send

Hourly ceilings on the two mails an anonymous visitor can cause, the
newsletter's confirmation link and a form's autoresponder, and the daily
budget of confirmation mails one address gets from all sites together. Each
purpose has its own pool. Past a limit the mail is withheld and the visitor
sees the same page; nothing tells the editor, so watch the warning log line or
the `[:kiln_cms, :anonymous_mail, :withheld]` event
([Mail withheld from anonymous requests](observability.md#mail-withheld-from-anonymous-requests)).
Each takes a whole number in its range; anything else, out-of-range numbers
included, keeps the default with a boot warning. Skipped in `:test`. See
[Hourly ceilings on confirmation mail](newsletter.md#hourly-ceilings-on-confirmation-mail)
and [How often an autoresponder is sent](forms.md#how-often-an-autoresponder-is-sent).

| Variable | Default | Purpose | Where it's read |
|----------|---------|---------|-----------------|
| `KILN_ANONYMOUS_MAIL_SITE_HOURLY` | `300` | Newsletter confirmations, and separately form autoresponders, one site sends in a clock hour. 1 to 1,000,000. Raise it for a site whose own sign-ups or form submissions exceed it. | [`config/runtime/console.exs`](../config/runtime/console.exs) |
| `KILN_ANONYMOUS_MAIL_INSTANCE_HOURLY` | `10000` | The same, for every site of the deployment together. 1 to 10,000,000. | [`config/runtime/console.exs`](../config/runtime/console.exs) |
| `KILN_NEWSLETTER_CONFIRM_ADDRESS_DAILY` | `5` | Newsletter confirmation mails one address gets in a day (UTC) from every site together, on top of each site's fixed one per ten minutes and three a day. 1 to 1,000. | [`config/runtime/console.exs`](../config/runtime/console.exs) |

### search (Meilisearch)

Opt into the typo-tolerant search backend by setting `MEILI_URL`; otherwise
Postgres full-text search is the only backend. Run `mix kiln.meili.reindex` once
after enabling. See [`docs/meilisearch.md`](meilisearch.md).

These variables set the **deployment's** instance. A site admin can index their
site into their own Meilisearch instead, from `/editor/site-search` (#1558),
with no redeploy; the instance set here stays in use for every site that hasn't
set one. A site's instance must be HTTPS and may not be a private address. An
internal instance belongs here, where the operator sets it.

| Variable | Default | Purpose | Where it's read |
|----------|---------|---------|-----------------|
| `MEILI_URL` | unset | Meilisearch server URL. Enables the backend when set. | [`config/runtime/prod/search.exs:13`](../config/runtime/prod/search.exs#L13) |
| `MEILI_MASTER_KEY` | unset | Meilisearch API master key. | [`config/runtime/prod/search.exs:17`](../config/runtime/prod/search.exs#L17), [`lib/kiln_cms/search/meilisearch.ex:14`](../lib/kiln_cms/search/meilisearch.ex#L14) |
| `MEILI_INDEX` | `kiln_content` | Index name. | [`config/runtime/prod/search.exs:18`](../config/runtime/prod/search.exs#L18) |

### search (chunked document embeddings)

Semantic search only (`config :kiln_cms, KilnCMS.Search, semantic: true`).

| Variable | Default | Purpose | Where it's read |
|----------|---------|---------|-----------------|
| `SEARCH_CHUNK_LONG_DOCUMENTS` | unset (`false`) | Embed the part of a long record's search text past the embedder's 512-token window as overlapping chunks, so hybrid search's block leg and the relevance floor see the whole record rather than its opening (#1940). Roughly 2× the embedding work for a corpus of long records; run `mix kiln.embed_all` after turning it on. Read with `fetch/1`, so an unset variable leaves a project overlay's `chunk_long_documents` in force. See [semantic-search-plan.md](semantic-search-plan.md#long-documents). | [`config/runtime/prod/search.exs:32`](../config/runtime/prod/search.exs#L32) |

### search relevance floor (#1936)

Runtime overrides for hybrid search's relevance floor, which is otherwise
compiled `config :kiln_cms, KilnCMS.Search` — so a retune, or a model-swap
window, is a restart rather than a deploy each way. Unset leaves the compiled
value (or a project overlay's) in force; an unusable value keeps it too, and
warns. See [semantic-search-plan.md](semantic-search-plan.md#relevance-floor)
for what the floor does and how to measure it.

| Variable | Default | Purpose | Where it's read |
|----------|---------|---------|-----------------|
| `SEARCH_SEMANTIC_MAX_DISTANCE` | unset (compiled `semantic_max_distance`, `nil` = no floor) | The floor: the cosine distance in `[0, 2]` beyond which a hit only judged legs returned is dropped. `0.0` is legal and is the model-swap setting — it drops every judged hit with any distance, for the window in which stored vectors and query vectors come from different models (keep `keyword_any` out of `SEARCH_SEMANTIC_FLOOR_LEGS` meanwhile). `2.0` floors nothing, the runtime spelling of "off". See [`KilnCMS.Search.semantic_max_distance/0`](../lib/kiln_cms/search.ex). | [`config/runtime/prod/search.exs:52`](../config/runtime/prod/search.exs#L52) |
| `SEARCH_SEMANTIC_FLOOR_LEGS` | unset (`semantic,block,tag`) | Which legs' hits the floor judges, comma-separated. Must include `semantic`, `block` and `tag`; may add `keyword_any` (the any-term relaxation, where junk on a long-prose corpus comes from) and `fuzzy`. `keyword`, `han`, `title`, `alias` and `compound` vouch for a hit and are refused. Add `keyword_any` together with chunked document vectors (#1940), or accept that a match in a long document's late passage is judged by a vector that never saw it. See [`KilnCMS.Search.semantic_floor_legs/0`](../lib/kiln_cms/search.ex). | [`config/runtime/prod/search.exs:70`](../config/runtime/prod/search.exs#L70) |
| `SEARCH_KEYWORD_ANY_IDF_COVERAGE` | unset (off) | The opt-in IDF-coverage variant, a share in `(0, 1]`: a `keyword_any` hit beyond the floor is kept when the query lexemes it matches carry at least this share of the query's IDF mass (per content type, over published documents). Acts only while `keyword_any` is in the floor legs. Shipped for measurement — the preregistered grid is `0.5`/`0.6`/`0.7`. See [`KilnCMS.Search.keyword_any_idf_coverage/0`](../lib/kiln_cms/search.ex). | [`config/runtime/prod/search.exs:82`](../config/runtime/prod/search.exs#L82) |
| `SEARCH_TERM_GATE` | unset (compiled `term_gate`, on) | The term-evidence gate (A6): `false` turns it off, `true` on, over an overlay's settings. On, a query most of whose terms are in neither a content type's vocabulary nor within an edit or two of a record's name is junk, and only the keyword, title and alias legs may answer it; a term one edit from a name is a typo, and the fuzzy leg also runs on the corrected query. Off, a synonym-only query is answered by the semantic legs again — and so is junk. See [`KilnCMS.Search.term_gate/0`](../lib/kiln_cms/search.ex). | [`config/runtime/prod/search.exs:94`](../config/runtime/prod/search.exs#L94) |
| `SEARCH_TERM_GATE_MIN_SHARE` | unset (`0.6`) | The share in `(0, 1]` of a query's terms that must have evidence for the gate to pass it — the bar when no term names a record outright (that bar, `min_share_named`, stays `0.5`). Higher calls more queries junk. See [`KilnCMS.Search.term_gate/0`](../lib/kiln_cms/search.ex). | [`config/runtime/prod/search.exs:102`](../config/runtime/prod/search.exs#L102) |

### vector search scan (measurement runs)

How the semantic legs scan pgvector's HNSW indexes. **Leave both unset on a
deployment serving traffic** — unset is what every release has always done
(`hnsw.iterative_scan = strict_order`, pgvector's default `ef_search` of 40).
They exist for a **measurement replica**: recall@k and MRR comparisons
(`mix kiln.search.eval`, `mix kiln.search.measure_floor`) taken at the default
ef_search carry approximate-recall noise, so measurement runs use ef_search 200
or exact. Read in every environment. Unlike every other variable in this
document, **an unusable value refuses to boot** instead of keeping the default
and warning: a typo that fell back to ef_search 40 would produce exactly the
numbers the setting exists to exclude. Setting both is refused too. The search
tasks take the same settings as `--ef-search N` / `--exact` for a local run,
and print the mode in effect in their header. See
[`KilnCMS.Search.VectorScan`](../lib/kiln_cms/search/vector_scan.ex) and
[semantic-search-plan.md](semantic-search-plan.md#measurement-runs).

| Variable | Default | Purpose | Where it's read |
|----------|---------|---------|-----------------|
| `KILN_HNSW_EF_SEARCH` | unset (pgvector's `40`) | `SET hnsw.ef_search = N` on every database connection, `1`–`1000` (pgvector's range). A wider candidate list per HNSW batch: better recall, more latency, still approximate. `200` is the measurement setting. Read with `Env.positive_integer/1`; out of range or unparseable refuses to boot. | [`config/runtime/search.exs:25`](../config/runtime/search.exs#L25) |
| `KILN_VECTOR_SEARCH_EXACT` | unset (`false`) | Exact vector search: `SET enable_indexscan = off` on every database connection, so no query can use an HNSW index and every vector query sorts its filtered rows by true distance. Btree indexes stay usable through bitmap scans (HNSW has none), but nothing gets an ordered index walk any more — **for a measurement replica only**. Parsed by the shared [on/off rules](#boolean-variables), except that an unrecognized value refuses to boot; set together with `KILN_HNSW_EF_SEARCH` it refuses to boot. | [`config/runtime/search.exs:32`](../config/runtime/search.exs#L32) |

### AI-assisted SEO drafting

Opt in by setting `SEO_MODEL`. Unset, the editor's suggest control never
renders and no content leaves the deployment — the deterministic SEO analysis
and score are unaffected either way. Like the other variables on this page these
are read in the production branch of `runtime.exs`; for dev or test, set
`config :kiln_cms, KilnCMS.Seo, …` in a config file. Prefer an on-prem model
(`ollama:`/`vllm:`); a hosted provider is announced at boot and in the editor,
and should be added to your DPA's subprocessor list. See [`docs/seo.md`](seo.md).

These AI variables (this section and the two after it) are the operator's
layer. A site admin can give their site its own provider, API key and models at
`/editor/site-ai` (#1557); that site then uses its own and none of these. See
[Per-site provider](ai-assist.md#per-site-provider).

| Variable | Default | Purpose | Where it's read |
|----------|---------|---------|-----------------|
| `SEO_MODEL` | unset | `req_llm` model spec, e.g. `ollama:llama3.1` or `anthropic:claude-sonnet-5`. Enables drafting when set. | [`config/runtime/prod/ai.exs:22`](../config/runtime/prod/ai.exs#L22) |
| `SEO_GENERATOR` | `KilnCMS.Seo.Generator.ReqLLM` | Override the adapter module with your own `KilnCMS.Seo.Generator`. | [`config/runtime/prod/ai.exs:24`](../config/runtime/prod/ai.exs#L24) |
| `ANTHROPIC_API_KEY`, `OPENAI_API_KEY`, … | unset | Provider credentials. **Read by `req_llm`, never by Kiln** — they don't enter Kiln's config or database. | `req_llm` |

### AI block assist in the editor

The body-copy twin of `SEO_MODEL`, and a **separate** switch: this one sends a
block's prose *and the editor's typed instruction* on each request, and returns
text bound for the page body. Setting `SEO_MODEL` alone leaves it off and the
per-block "AI assist" control never renders. Same on-prem preference and same
boot warning for a hosted provider. See [`docs/ai-assist.md`](ai-assist.md).

| Variable | Default | Purpose | Where it's read |
|----------|---------|---------|-----------------|
| `ASSIST_MODEL` | unset | `req_llm` model spec, e.g. `ollama:llama3.1`. Enables block assist when set. | [`config/runtime/prod/ai.exs:45`](../config/runtime/prod/ai.exs#L45) |
| `ASSIST_GENERATOR` | `KilnCMS.Assist.Generator.ReqLLM` | Override the adapter module with your own `KilnCMS.Assist.Generator`. | [`config/runtime/prod/ai.exs:47`](../config/runtime/prod/ai.exs#L47) |

### generated answers for `/api/ask`

The third AI switch, and the one to think hardest about, because it is the only
one a **stranger** can trigger: `/api/ask` is a public, anonymous endpoint.
Unset, it stays what it is by default — retrieval-only, returning cited
published passages, `"answer": null` and `"generation": "disabled"` — and
nothing leaves the deployment.

Only *published, world-readable* content is ever retrieved, so no draft can
reach the model whatever the setting. Generation carries its own rate-limit
buckets on top of the pipeline's per-IP limiter, keyed on the client address for
anonymous callers; an exhausted bucket degrades to retrieval-only rather than
refusing the request, and says so — `"generation": "rate_limited"` with a
`retry_after`, so a client can tell a throttle from a switch. Same on-prem
preference and same boot warning for a hosted provider. See
[`docs/rag.md`](rag.md).

| Variable | Default | Purpose | Where it's read |
|----------|---------|---------|-----------------|
| `ASK_MODEL` | unset | `req_llm` model spec, e.g. `ollama:llama3.1`. Enables generated answers when set. | [`config/runtime/prod/ai.exs:73`](../config/runtime/prod/ai.exs#L73) |
| `ASK_GENERATOR` | `KilnCMS.Ask.Generator.ReqLLM` | Override the adapter module with your own `KilnCMS.Ask.Generator`. | [`config/runtime/prod/ai.exs:75`](../config/runtime/prod/ai.exs#L75) |
| `ASK_RERANK` | unset (`false`) | Rerank `/api/ask`'s retrieved candidates with the `KilnCMS.Search` cross-encoder (`bge-reranker-base`) — the ask path **only**. `KilnCMS.Search`'s `rerank` is the other switch, and it reranks every search surface on every query; this one is a bounded, per-question cost (at most `limit` candidates per content type). It fixes the *order* of what the fused legs returned, not recall, and the cross-encoder runs on the CPU — measure a question's cost on your host first; the deployment that asked for it has no AVX2. Read with `fetch/1`, so an unset variable leaves a project overlay's `config :kiln_cms, KilnCMS.Ask, rerank: true` in force. See [rag.md](rag.md#reranking-ask-sources). | [`config/runtime/prod/ai.exs:97`](../config/runtime/prod/ai.exs#L97) |
| `SEARCH_RERANK_MODE` | unset (`replace`) | How a rerank combines with the fused order on every reranked surface: `replace` (the reranker's order and 0–1 score outright, as always), `rrf` (Reciprocal Rank Fusion of the fused rank and the rerank rank, k = 60) or `rrf:<k>`. A blended hit's `score` is its blend, `1/(k + fused rank) + 1/(k + rerank rank)`. Anything else keeps the configured mode and is reported. See [rag.md](rag.md#reranking-ask-sources). | [`config/runtime/prod/ai.exs:124`](../config/runtime/prod/ai.exs#L124) |
| `ASK_RERANK_MODE` | unset (`SEARCH_RERANK_MODE`'s) | As `SEARCH_RERANK_MODE`, for `/api/ask` alone. | [`config/runtime/prod/ai.exs:128`](../config/runtime/prod/ai.exs#L128) |
| `ASK_RERANK_SCOPE` | unset (`section`) | Where `/api/ask` reranks: `section` (each content type's candidates, one call per section) or `union` (the sections merged by fused score, the top 30 reranked in one call). `union` waits on a held-out measurement before it becomes the default (#1937). | [`config/runtime/prod/ai.exs:132`](../config/runtime/prod/ai.exs#L132) |
| `ASK_RERANK_PIN` | unset (`false`) | In the `union` scope, hold every source the question names (its title or a flagged name field matched) at its fused rank and rerank only the rest. Read with `fetch/1`. | [`config/runtime/prod/ai.exs:136`](../config/runtime/prod/ai.exs#L136) |

### rich embed cards (oEmbed, #489)

Off by default, and **enabling it is egress**: the server makes an outbound
HTTPS request when an editor saves a document containing an embed block whose
URL one of the curated providers claims. With it off, an embed renders exactly
as it always has — a bare figure for anything but YouTube and Vimeo, which are
framed without any network call.

Requests only ever go to the provider endpoints listed in
`KilnCMS.OEmbed.Provider` — never to a URL discovered from content — and through
the address-pinned, size-capped `KilnCMS.SafeFetch`. The provider's `html` is
discarded rather than sanitized; only title, author, provider name and a
thumbnail are stored, and the thumbnail must be on that provider's own CDN.

| Variable | Default | Purpose | Where it's read |
|----------|---------|---------|-----------------|
| `OEMBED_ENABLED` | `false` | Resolve oEmbed metadata so embeds render as cards. | [`config/runtime/prod/oembed.exs:27`](../config/runtime/prod/oembed.exs#L27) |
| `OEMBED_PROVIDERS` | unset (all) | Comma-separated provider names to **narrow** the built-in list. Cannot add one — a new provider is a host this server dials, so it is a code change. | [`config/runtime/prod/oembed.exs:29`](../config/runtime/prod/oembed.exs#L29) |

### outbound link checking (#474)

Neither of these switches the feature on. Outbound checking is **opt-in per
site**, in the console at `/editor/links`, because it is the site's content that
decides which third parties get requested — see
[`docs/link-checking.md`](link-checking.md). An unconfigured deployment with no
site opted in makes no outbound requests at all, so the sweep is scheduled
everywhere by default.

Internal links need none of this: they are checked by a database query in the
editor's advisory panel, with no switch and no schedule.

| Variable | Default | Purpose | Where it's read |
|----------|---------|---------|-----------------|
| `KILN_LINK_CHECK_CRON` | `20 4 * * *` | Oban cron expression for the sweep. `false` (or an unparseable value, which warns on stderr) leaves it unscheduled, for a deployment driving `KilnCMS.Links.Sweep.run/0` from its own scheduler. | [`config/runtime.exs`](../config/runtime.exs) |
| `KILN_LINK_CHECK_USER_AGENT` | `KilnCMS-LinkCheck (+github.com/…)` | What the checker calls itself to every site it asks about. Worth setting to something with your own contact URL: it is what an operator on the receiving end reads before deciding whether to block you. Deliberately carries **no version** — a link checker announces itself to every site an author has ever cited, and a build number there is a permanent broadcast of what to try. | [`config/runtime.exs`](../config/runtime.exs) |

### editorial tasks (#501)

Safe to leave scheduled everywhere: with no tasks assigned in any org, the
digest sweep enqueues nothing.

| Variable | Default | Purpose | Where it's read |
|----------|---------|---------|-----------------|
| `KILN_TASK_DIGEST_CRON` | `0 8 * * *` | Oban cron expression for the daily due-soon/overdue task digest email. `false` (or an unparseable value, which warns on stderr) leaves it unscheduled, for a deployment driving the equivalent itself. | [`config/runtime.exs`](../config/runtime.exs) |

### Web Push notifications (#628)

Unset ⇒ push is **off** for every site that hasn't generated its own key:
`/editor/settings` never offers the toggle there and nothing is sent. A site
admin can instead generate a key pair for their site at `/editor/site-push`
(#1560), with no variables and no redeploy. These variables stay the default
for every site without its own pair, and a device subscribed with them keeps
them after its site generates one. Generate a pair with `mix kiln.vapid.gen` (the same format
`npx web-push generate-vapid-keys` emits, so an existing pair carries over).

Rotating the pair invalidates every live subscription — the push service answers
`403`, the row is pruned, and reviewers must re-enable notifications on each
device. Notifications never carry draft content; see
[`KilnCMS.Push`](../lib/kiln_cms/push.ex).

`KILN_PUSH_PAYLOAD` decides how much a notification says:

- **`full`**: what happened (waiting for review, published, returned to
  draft), the content type's name, a link to a filtered list, and the site's
  icon.
- **`minimal`**: "New notification" and a link to the inbox, the same for
  every event and site, in the installation's default language. Choose it
  where a content type's name alone says too much. It doesn't say which
  site it is about: tapping it opens the inbox of the site the device
  subscribed on, which lists only that site's items. For someone who is an
  editor or admin of several sites, that inbox also says where else they have
  unread notifications ("3 unread on Clinic B"), with a link to that site's
  inbox. If `KILN_CONSOLE_HOST` is unset it says only that another site has
  some, not which one or how many. A platform admin is told only about sites
  they are a member of. If Kiln is already open on the device, tapping the
  notification only brings it to the front: open the inbox from there.

| Variable | Default | Purpose | Where it's read |
|----------|---------|---------|-----------------|
| `KILN_VAPID_PUBLIC_KEY` | unset | base64url, unpadded, uncompressed P-256 point (65 bytes). Handed to the browser as `applicationServerKey` when it subscribes, and published in the VAPID header so a push service can verify the signature. Must be the public half of `KILN_VAPID_PRIVATE_KEY` — a mismatched pair disables push and logs an error at the first send rather than failing per message months later. | [`config/runtime.exs`](../config/runtime.exs) |
| `KILN_VAPID_PRIVATE_KEY` | unset | base64url, unpadded, the 32-byte scalar. **A secret**: anyone holding it can push a notification to every subscriber of this deployment. Keep it with the rest of the secret store, not in shell history or a committed `.env`. | [`config/runtime.exs`](../config/runtime.exs) |
| `KILN_VAPID_SUBJECT` | the deployment's public base URL | A contactable `mailto:` or `https:` URL, so a push service operator can reach whoever is sending (RFC 8292 §2.1). | [`config/runtime.exs`](../config/runtime.exs) |
| `KILN_PUSH_PAYLOAD` | `minimal` under `KILN_CRYPTO_PROFILE=pq_required`, else `full` | How much a push notification says: `full` or `minimal`, above. Read when a push is sent, so queued ones follow it. Any other value stops boot. | [`config/runtime/push.exs`](../config/runtime/push.exs) |

### events, the "what's on" index (#766)

Safe to leave scheduled everywhere: a site with no event-shaped content does one
indexed probe per content type and matches nothing. See
[`docs/events.md`](events.md).

| Variable | Default | Purpose | Where it's read |
|----------|---------|---------|-----------------|
| `KILN_OCCURRENCE_SWEEP_CRON` | `50 * * * *` | Oban cron expression for the sweep that advances `next_occurrence_at` once an occurrence has gone by. **The interval is how stale the listing may be** — a finished event keeps its place until the next run — so shorten it on a site whose events turn over during the day. `false` (or an unparseable value, which warns on stderr) leaves it unscheduled, for a deployment driving `KilnCMS.Events.Sweep.run/0` from its own scheduler. | [`config/runtime.exs`](../config/runtime.exs) |
| `KILN_FEDERATION_NONCE_SWEEP_CRON` | `40 * * * *` | When `KilnCMS.Federation.SeenSignatureSweeper` removes expired rows from the inbound-signature replay store (#967). Hygiene, not security: an expired row cannot verify anyway. `false` disables. | [`config/runtime/schedules.exs:40`](../config/runtime/schedules.exs#L40) |
| `KILN_HEALTH_SWEEP_CRON` | `30 7 * * *` | Oban cron expression for the content-freshness sweep: finds published content whose `health` has gone `:overdue`/`:expired` and dispatches one automation event per record, so a rule can turn staleness into an assigned task. Daily is the right period — a review cadence is measured in months. Scheduled before the task digest so a task it raises lands in that morning's email rather than tomorrow's. Safe everywhere: with no review cadences set it matches nothing. `false` (or an unparseable value, which warns on stderr) leaves it unscheduled, for a deployment driving `KilnCMS.CMS.HealthSweep.run/0` itself. See [`docs/content-lifecycles.md`](content-lifecycles.md). | [`config/runtime.exs`](../config/runtime.exs) |
| `KILN_SECURITY_LOG_PRUNE_CRON` | `20 3 * * *` | Oban cron expression for the job that deletes security-log events (#2241) older than each site's retention window (365 days unless an admin set another on `/editor/security-log`, and never fewer than `KILN_SECURITY_LOG_MIN_RETENTION_DAYS`; `0` keeps events forever and that site is skipped). Daily, off-peak. `false` (or an unparseable value, which warns on stderr) leaves it unscheduled, for a deployment driving `KilnCMS.Security.prune/1` itself, in which case events are kept until erasure. A site's retention window is a per-site setting, not an environment variable; the instance log's is `KILN_INSTANCE_SECURITY_LOG_RETENTION_DAYS` below. See [`docs/security-events.md`](security-events.md). | [`config/runtime/schedules.exs`](../config/runtime/schedules.exs) |
| `KILN_SECURITY_LOG_MIN_RETENTION_DAYS` | `90` | The fewest days a **site's** security log keeps an event: the operator's minimum. A site admin may set the site's window on `/editor/security-log` to `0` (keep forever) or to at least this many days; a lower value is refused for every account, platform admins included, and there is no in-app override. A site whose saved window is below it keeps events for this many days, and the page says so. The prune job above never deletes a site's event younger than this, whatever the site's setting. With no saved window and a minimum above `365`, a site keeps events for the minimum. A value outside `1`..`36500` (or unparseable) warns on stderr and keeps `90`. It does not apply to `KILN_INSTANCE_SECURITY_LOG_RETENTION_DAYS` below. See [`docs/security-events.md`](security-events.md#set-how-long-events-are-kept). | [`config/runtime/schedules.exs`](../config/runtime/schedules.exs) |
| `KILN_INSTANCE_SECURITY_LOG_RETENTION_DAYS` | `365` | How many days the **instance** security log (#2541, events about the installation rather than a site, such as a canceled backup; platform admins only) keeps an event; the prune job above deletes older ones. `0` keeps them forever, raw IP addresses included. No site admin's setting decides it, since the log is not a site's. A value outside `0`..`36500` (or unparseable) warns on stderr and keeps the default. See [`docs/security-events.md`](security-events.md#the-instance-log). | [`config/runtime/schedules.exs`](../config/runtime/schedules.exs) |
| `KILN_PRIVATE_ARGS_SCRUB_CRON` | `50 4 * * *` | Oban cron expression for the job that drops private arguments from finished jobs (#2992, `KilnCMS.Jobs.PrivateArgsScrub`): the submitted data and the autoresponder address of form mail jobs queued by an earlier release, the address, title, actor name and excerpt or note of workflow and task mail jobs queued by a release before #3019, and the document snapshot of automation jobs. A job drops them itself when it finishes; this catches rows that kept them, a job killed mid-run and later discarded by `Oban.Lifeline` above all, and rows finished under an earlier release. Jobs still waiting to run are left alone. Daily is enough, because a killed job is discarded only after `KILN_OBAN_RESCUE_AFTER_MINUTES`. Besides this schedule, each boot queues one run ten minutes out (`config :kiln_cms, :private_args_scrub_on_boot, false` turns that off; it is not an environment variable). `false` (or any [off-spelling](#cron-variables), in any case, such as `Off` or `NO`, or blank; or an unparseable value, which warns on stderr) leaves it unscheduled, and a killed job then keeps its args until the next boot. Run it by hand with `bin/kiln_cms eval 'KilnCMS.Release.scrub_job_args()'`. Read in every environment; the end-to-end config turns it off. See [Job args retention](data-flows.md#job-args-retention). | [`config/runtime/schedules.exs:139`](../config/runtime/schedules.exs#L139) |
| `KILN_FORM_RETENTION_CRON` | `40 3 * * *` | Oban cron expression for the job that deletes form entries past their retention (#2265, `KilnCMS.Forms.RetentionWorker`): each form keeps its entries for its own setting, else the site's default (**Forms → Form settings**), else forever. Every status is deleted, spam included, and each form that lost entries gets a `form_entries_deleted` event in the site's security log. An entry is deleted at the first run after its time is up, so daily means up to a day late. `false` (or any [off-spelling](#cron-variables), in any case, such as `Off` or `NO`, or blank; or an unparseable value, which warns on stderr) leaves it unscheduled, and entries are kept until it is turned back on. Read in every environment; the end-to-end config turns it off. | [`config/runtime/schedules.exs:148`](../config/runtime/schedules.exs#L148) |
| `KILN_FORM_FILE_SWEEP_CRON` | `20 * * * *` | Oban cron expression for the job that deletes the files of form entries that are gone, and uploads that never became an entry (#2263, `KilnCMS.Forms.FileSweepWorker`). It has work only on a site whose forms have a **File upload** field ([Take a file on a form](forms.md#take-a-file-on-a-form)). Runs on the `media_maintenance` queue, so a deployment with its own `queues:` list must add that queue. `false` (or any [off-spelling](#cron-variables), or blank) removes it. Deleting an entry still queues the job for its files, but a file that job couldn't delete, and an abandoned upload, then stay forever. Read in every environment; the end-to-end config turns it off. | [`config/runtime/schedules.exs:242`](../config/runtime/schedules.exs#L242) |
| `KILN_REGISTRATION_EXPIRY_CRON` | `20 4 * * *` | Oban cron expression for the job that turns away registrations still unconfirmed after a site's **Turn away unconfirmed registrations after (days)** (#2515, `KilnCMS.Accounts.Registrations.ExpiryWorker`; [how a site sets it](account-administration.md#turn-away-unconfirmed-registrations-automatically)). Each run rejects, oldest first and at most 1,000 per site, the waiting rows whose applicant never confirmed their address and registered more than that many days ago; it keeps every account, mails nobody, and records a `registration_rejected` event with `expired` `true` for each row. Does nothing on a site with no number set, which is every site until an admin sets one. A row is turned away at the first run after its time is up, so daily means up to a day late. `false` (or any [off-spelling](#cron-variables), in any case, such as `Off` or `NO`, or blank; or an unparseable value, which warns on stderr) leaves it unscheduled: such registrations then wait until an admin rejects them, and the Registrations page says "The expiry job is turned off on this server" beside the setting. Read in every environment; the end-to-end config turns it off. | [`config/runtime/schedules.exs:214`](../config/runtime/schedules.exs#L214) |
| `KILN_ADMIN_ALLOWLIST_LAPSE_CRON` | `*/5 * * * *` | Oban cron expression for the job that records an admin allowlist nobody confirmed within its 10 minutes (#3941, `KilnCMS.Security.AdminAllowlistLapseWorker`; [Confirming a change that narrows the list](admin-allowlist.md#confirming-a-change-that-narrows-the-list)) in the site's security log, and clears the entries that were waiting. It enforces nothing: a list stops being confirmable when its time is up, whether the job runs or not. `false` (or any [off-spelling](#cron-variables), or blank or invalid, which warns on stderr) leaves it unscheduled, and a lapse is then recorded only when a later save, discard or server command clears the list. | [`config/runtime/schedules.exs`](../config/runtime/schedules.exs) |
| `KILN_BILLING_WEBHOOK_PURGE_CRON` | `50 3 * * *` | Oban cron expression for the job that deletes recorded payment-provider webhook events past their retention (#3303, `KilnCMS.Billing.WebhookEventPurgeWorker`). Each recorded event keeps the provider's payload, which carries the customer's email, name and amounts. Only settled events (`processed` and `ignored`) are deleted; one that is still `received`, `processing` or `failed`, or that the sweeper gave up on, is kept for an operator whatever its age. Runs whether or not billing is configured. `false` (or any [off-spelling](#cron-variables), in any case, such as `Off` or `NO`, or blank; or an unparseable value, which warns on stderr) leaves it unscheduled, and events are then kept forever. The end-to-end config turns it off. See [`docs/memberships.md`](memberships.md#retention-of-recorded-events). | [`config/runtime/schedules.exs`](../config/runtime/schedules.exs) |
| `KILN_BILLING_WEBHOOK_EVENT_RETENTION_DAYS` | `30` | How many days a settled payment-provider webhook event is kept before the job above deletes it, counted from when it was received. At least `7`: the recorded event is also what makes a provider's redelivery a no-op, and Stripe retries for up to 3 days. A value outside `7`..`36500` (or unparseable) warns on stderr and keeps the default. | [`config/runtime/schedules.exs`](../config/runtime/schedules.exs) |
| `KILN_DOCUMENT_EVENT_PRUNE_CRON` | `10 4 * * *` | Oban cron expression for the job that deletes block events past their retention (`KilnCMS.History.PruneWorker`). Every save that changes the blocks of a document, of any content type, appends to `document_events`; for each document the job deletes the events below its newest snapshot older than `KILN_DOCUMENT_EVENT_RETENTION_DAYS`, and keeps that snapshot and everything after it. Daily, off-peak. `false` (or any [off-spelling](#cron-variables), or an unparseable value, which warns on stderr) leaves it unscheduled, and every event is then kept. The end-to-end config turns it off. See [`docs/data-flows.md`](data-flows.md#audit-trail-vs-user-erasure-219). | [`config/runtime/schedules.exs`](../config/runtime/schedules.exs) |
| `KILN_DOCUMENT_EVENT_RETENTION_DAYS` | `90` | How many days of block events (`document_events`) a document keeps behind its newest snapshot; the prune job above deletes what is older. A document's current state always replays, and so does its history back to the newest snapshot older than the window, so a document nobody has saved since keeps its short log whatever its age. Going back further than that returns an empty document. `0` keeps every event forever. A value outside `0`..`36500` (or unparseable) warns on stderr and keeps the default. | [`config/runtime/schedules.exs`](../config/runtime/schedules.exs) |
| `KILN_BILLING_RECONCILE_CRON` | `25 * * * *` | Oban cron expression for the sweep that repairs paid memberships whose provider events were lost (#3304, `KilnCMS.Billing.ReconcileWorker`): each membership that holds a provider subscription, and is `active` or `past_due` with a period that ended more than a day ago, or has no stored period end or is `incomplete` with nothing happening to it for a day (#3878), is checked against the payment provider and its reported state applied. At most 100 per site per run, the one checked longest ago first; a row is asked about again after about 6 hours, or 1 hour when the check failed, so a schedule sparser than hourly also makes those waits longer. A no-op until billing is configured; when it is set up but a credential can't be read, a run checks nothing and logs a warning ([why](memberships.md#when-the-reconcile-cannot-read-its-credentials)). `false` (or any [off-spelling](#cron-variables), in any case, such as `Off` or `NO`, or blank; or an unparseable value, which warns on stderr) leaves it unscheduled, and a membership whose cancellation was lost keeps granting access, while one whose payment event was lost keeps granting none. The end-to-end config turns it off. See [`docs/memberships.md`](memberships.md#reconciling-memberships-with-the-provider). | [`config/runtime/schedules.exs`](../config/runtime/schedules.exs) |
| `KILN_OCCURRENCE_BACKFILL_ON_BOOT` | `true` | Whether booting enqueues the one-off backfill that gives pre-existing content its first `next_occurrence_at`. On, because the alternative is an upgrade step someone has to remember and the index is empty until they do. The same job recomputes every stored date when a release changes how recurrence rules expand. It runs ten minutes after boot on the `occurrence_backfill` Oban queue, which a deployment that builds its own `queues:` list must include. Deduplicated per recurrence engine version per day at the database level, so a rolling deploy queues one job across replicas and a release with a new engine always gets its own run; a redundant pass writes nothing, which also makes it a repair pass for a value knocked out of sync. Set `false` to run `mix kiln.occurrences.backfill` (in a release, `bin/kiln_cms rpc 'KilnCMS.Events.Backfill.run()'`) yourself. | [`config/runtime/schedules.exs`](../config/runtime/schedules.exs) |

### error tracking (Sentry)

Enabled in any environment only when `SENTRY_DSN` is set; otherwise every Sentry
capture is a no-op. See [`docs/observability.md`](observability.md).

| Variable | Default | Purpose | Where it's read |
|----------|---------|---------|-----------------|
| `SENTRY_DSN` | unset | Sentry DSN (`https://<publickey>@o0.ingest.sentry.io/0`, or your own host when self-hosting). Enables error reporting when set. **Where to get it:** the Sentry project's Settings → Client Keys (DSN). It is not confidential in the strict sense — browser SDKs ship it publicly — but it does authorize writes to the project, so handle it like a credential anyway. | [`config/runtime/observability.exs:15`](../config/runtime/observability.exs#L15) |
| `SENTRY_ENV` | `config_env()` | Environment name tag for Sentry events. | [`config/runtime/observability.exs:18`](../config/runtime/observability.exs#L18) |
| `RELEASE_VSN` | unset | Release version tag (set automatically by the release runtime) to pin regressions to a deploy. | [`config/runtime/observability.exs:21`](../config/runtime/observability.exs#L21) |

### distributed tracing (OpenTelemetry)

Enabled only when `OTEL_EXPORTER_OTLP_ENDPOINT` is set, which flips the
`:otel_enabled` flag and points the OTLP exporter at the collector. See
[`docs/observability.md`](observability.md).

| Variable | Default | Purpose | Where it's read |
|----------|---------|---------|-----------------|
| `OTEL_EXPORTER_OTLP_ENDPOINT` | unset | OTLP collector endpoint — anything that speaks OTLP: a local `otel-collector`, Grafana Alloy, Jaeger, or a vendor's ingest URL. Enables tracing when set. Port 4318 is the conventional HTTP port, 4317 gRPC; match it to the protocol below. | [`config/runtime/observability.exs:31`](../config/runtime/observability.exs#L31) |
| `OTEL_SERVICE_NAME` | `kiln_cms` | Service name attached to spans. Free-form — this is how the deployment is labelled in the tracing UI. | [`config/runtime/observability.exs:43`](../config/runtime/observability.exs#L43) |
| `OTEL_EXPORTER_OTLP_PROTOCOL` | `http_protobuf` | OTLP protocol: `http_protobuf`, `http_json` or `grpc`. | [`config/runtime/observability.exs:47`](../config/runtime/observability.exs#L47) |
| `OTEL_EXPORTER_OTLP_HEADERS` | unset | Standard OTLP headers, as comma-separated `key=value` pairs (`api-key=abc123,x-tenant=acme`) — usually the ingest credential from whichever vendor `OTEL_EXPORTER_OTLP_ENDPOINT` points at. Honored by the exporter library, not by Kiln. | OpenTelemetry exporter (standard `OTEL_*`) |

### metrics exporter (Prometheus, #1362)

Off by default. When `KILN_METRICS_ENABLED` is on, `GET /metrics` is served in
the Prometheus text format on a listener of its own. It is never a route on the
public endpoint. With the exporter off, no port is opened and nothing records
the metrics. See [`docs/observability.md`](observability.md) for the exposure
options and a scrape config.

| Variable | Default | Purpose | Where it's read |
|----------|---------|---------|-----------------|
| `KILN_METRICS_ENABLED` | `false` | Starts the metrics reporter and its `/metrics` listener. Unrecognized values keep it off and warn. | [`config/runtime/observability.exs:57`](../config/runtime/observability.exs#L57) |
| `KILN_METRICS_PORT` | `9568` | Port for the `/metrics` listener. Must differ from `PORT`. An unparseable value keeps the default and warns. A port above 65535 fails the boot, loudly. | [`config/runtime/observability.exs:63`](../config/runtime/observability.exs#L63) |
| `KILN_METRICS_BIND` | `loopback` | `loopback` (127.0.0.1) suits an agent on the same host or pod. `all` binds every interface, for a scraper on a private network; don't publish the port. Other values, including an IP address, keep `loopback` and warn. | [`config/runtime/observability.exs:72`](../config/runtime/observability.exs#L72) |
| `KILN_METRICS_TOKEN` | unset | When set, a scrape must send `Authorization: Bearer <token>` as its only `Authorization` value; the scheme is matched in any case and surrounding whitespace is trimmed. It is compared in constant time, and anything else gets `401`. A blank value counts as unset. Recommended with `KILN_METRICS_BIND=all`; without a token, that combination logs a warning at boot. | [`config/runtime/observability.exs:78`](../config/runtime/observability.exs#L78) |

### tamper-evident history & content signing (#356, #340)

Every publish folds the document's version chain into a canonical hash and
records it append-only in `history_anchors`, RSA-signed when a signing key is
configured. See [editorial-consent.md](editorial-consent.md) and
[`KilnCMS.Governance.Chain`](../lib/kiln_cms/governance/chain.ex).

| Variable | Default | Purpose | Where it's read |
|----------|---------|---------|-----------------|
| `KILN_AUDIT_ANCHORS_ENABLED` | `true` | The tamper-evident history master switch (#356). `Chain.extend/2` requires **both** this and `KILN_AUDIT_ANCHOR_EVERY_WRITE` below, so turning this off is a complete kill switch for anchoring regardless of the per-write setting. Set to `false`/`0`/`no`/`off` to disable, recoverable at runtime without a rebuild (#611 — before this variable existed, the only way back was a rebuild with `:audit_anchors_enabled` compiled to `true`). Only a recognized spelling writes config; an unrecognized value keeps the default (`true`) — the safe side, opposite of `KILN_AUDIT_ANCHOR_EVERY_WRITE`'s. Ignored under `MIX_ENV=test`. | [`config/runtime/governance.exs:24`](../config/runtime/governance.exs#L24) |
| `KILN_AUDIT_ANCHOR_EVERY_WRITE` | `false` | Set to `true`/`1`/`yes`/`on` to anchor **every** versioned write, not just publishes — #356's "sign every version, not just published artifacts". Closes the window between two publishes, at the cost of one signature and one `history_anchors` row per save — **and** of autosave coalescing, which cannot collapse rows an anchor has committed to, so every debounced draft save keeps its own version row (#671; `docs/editorial-consent.md` has the reasoning). A regulated deployment wants this; a blog does not. Read at runtime so it can be turned off without rebuilding the image — this governs only the per-write extension; it is a no-op whenever `KILN_AUDIT_ANCHORS_ENABLED` above is off. Only a recognized spelling writes config, so an unrecognized value keeps the configured default rather than being read as "off" — silently not signing is the dangerous direction. Ignored under `MIX_ENV=test` so the suite stays deterministic. | [`config/runtime/governance.exs:51`](../config/runtime/governance.exs#L51) |
| `KILN_PROVENANCE_PRIVATE_KEY` | unset | PKCS#1 RSA private key PEM (`BEGIN RSA PRIVATE KEY`) used to sign history anchors and C2PA-*style* content manifests (#340). Unset ⇒ anchors are stored **unsigned** — still an integrity checksum, but the anchor row itself is no longer tamper-proof, and `verify` reports `:unsigned` rather than `:verified`. The key source is configurable (`config :kiln_cms, KilnCMS.Provenance, signing_key:`); this var is only the default `{:env, …}` binding, so a deployment that set `signing_key: :dkim` or a `{:file, …}` in source ignores it. It is a multi-line PEM: write it as an escaped one line (double-quoted, each newline a literal `\n` — unescaped on read, #609) or as a double-quoted true multi-line value, or mount it via `KILN_PROVENANCE_KEY_FILE`. PKCS#8 is rejected — convert with `openssl rsa -in key.pem -traditional -out key-pkcs1.pem` (the `-out` matters — without it the private key streams to stdout instead of a file). | [`config/config.exs:979`](../config/config.exs#L979) |
| `KILN_PROVENANCE_KEY_FILE` | unset | Path to the same PEM, mounted as a file (Docker/K8s secret). Sets `signing_key: {:file, …}` at runtime — before #608 this shape existed only in `config/config.exs`, i.e. only with a rebuild. It replaces `signing_key` **wholesale**, so it wins over `KILN_PROVENANCE_PRIVATE_KEY` (mount the file first, unset the var after) but equally over a source-configured `:dkim` or `{:file, …}` — setting it switches the signing key, and every new anchor gets a new `key_id`. | [`config/runtime/feature_gates.exs:84`](../config/runtime/feature_gates.exs#L84) |
| `KILN_PROVENANCE_ML_DSA_KEY_FILE` | unset | Path to an ML-DSA-65 private key PEM, mounted as a file (#3829), for a manifest's second signature. Make one with `openssl genpkey -algorithm ML-DSA-65 -out key.pem` (OpenSSL 3.5 or later). Unset ⇒ Kiln generates one and stores it encrypted, so most deployments need not set this. Set, it takes the generated key's place, which keeps verifying as retired: a file that can't be read, holds another kind of key or is revoked is reported at boot, and no other key signs instead. It must be on every node, and its public half belongs in `KILN_PROVENANCE_RETIRED_KEY_FILES` before you replace it. A file only, with no inline variable. Sets `ml_dsa_signing_key: {:file, …}`. Ignored under `MIX_ENV=test`. See [provenance.md](provenance.md#mount-an-ml-dsa-65-key-of-your-own). | [`config/runtime/feature_gates.exs:94`](../config/runtime/feature_gates.exs#L94) |
| `KILN_PROVENANCE_REQUIRE_BOTH_SIGNATURES` | `false` | Set to `true`/`1`/`yes`/`on` to take a manifest for `verified` only when it has an ML-DSA-65 signature beside its RSA one (#3829). One that rests on RSA alone then reads `unverifiable`, with `reason: "signature_required"`, or `"signature_not_checked"` on a server without ML-DSA-65: never `tampered`. **Re-fire existing content first** (`mix kiln.refire_all`) and turn this on once `mix kiln.provenance.coverage` counts every published artifact under "Both signatures", or older content stops verifying. On with no ML-DSA-65 key to sign with, everything published is unverifiable, which is warned about at boot and on the console's home page. History anchors and checkpoints have an RSA signature only and are not affected. Parsed by the shared [on/off rules](#boolean-variables), so an unrecognized value keeps the default and warns. Ignored under `MIX_ENV=test`. Steps: [provenance.md](provenance.md#require-both-signatures). | [`config/runtime/feature_gates.exs:105`](../config/runtime/feature_gates.exs#L105) |
| `KILN_PROVENANCE_RETIRED_KEY_FILES` | unset | Comma-separated **paths** to the public halves of keys that no longer sign but must still verify. Sets `:retired_key_files`, which `KeyRegistry.retired/0` **unions** with any `:retired_keys` configured in source — so the env route can only add verification keys, never drop one. (That holds because this var is the sole writer of `:retired_key_files`; put source config in `:retired_keys`.) Blank entries are ignored, so a trailing comma is harmless, and a value with no paths at all warns and changes nothing rather than clearing the list. An unreadable path is logged and skipped rather than blinding the keys that do resolve. A file may hold an RSA or an ML-DSA-65 public key; an ML-DSA-65 one is published in `additional_keys`, not `keys`, and verifies only the second signature of a manifest that has two ([provenance.md](provenance.md#manifests-with-two-signatures)). Paths only — a public key is multi-line too — and since `,` separates and each entry is trimmed, a path containing a comma or significant leading/trailing whitespace can't be expressed here; use `retired_keys` in source for those. | [`config/runtime/feature_gates.exs:129`](../config/runtime/feature_gates.exs#L129) |
| `KILN_PROVENANCE_REVOKED_KEY_IDS` | unset | Key ids this deployment no longer trusts, separated by commas or whitespace. An id is `sha256:` and 64 hex digits, as `/api/provenance/public-key` lists it; case, surrounding space and the `sha256:` prefix are optional. A revoked key verifies nothing (its manifests read `unverifiable` with `reason: "revoked_key"`, except that one an ML-DSA-65 key also signed stays `verified` when only its RSA key is revoked), is never published in the public key's `keys[]` or `additional_keys[]` (its id is listed in `revoked` instead) and never signs, whether it is a retired key, the key `/setup` generated, or the mounted key itself. ML-DSA-65 keys are revoked the same way. Revoking the active RSA key leaves nothing to sign with, so mount the replacement (`KILN_PROVENANCE_KEY_FILE`, or `KILN_PROVENANCE_ML_DSA_KEY_FILE` for a mounted ML-DSA-65 key, without which manifests get an RSA signature alone) in the same deploy. The ML-DSA-65 key Kiln generated is [rotated first](provenance.md#if-the-generated-ml-dsa-65-key-leaked) instead. Sets `:revoked_key_ids_env`, which `KeyRegistry.revoked/0` **unions** with any `:revoked_key_ids` configured in source, so the env route can add revocations and never undo one. **A malformed entry refuses to boot**, naming its position but not its text, so a typo can't leave the key it meant to revoke trusted; a value with only separators warns and changes nothing. Keep an id listed for good: removing it, or rolling back to a release without this variable, trusts the key again. Read at boot, on each node. Ignored under `MIX_ENV=test`. See [provenance.md](provenance.md#revoke-a-key-you-no-longer-trust). | [`config/runtime/feature_gates.exs:167`](../config/runtime/feature_gates.exs#L167) |
| `KILN_PROVENANCE_ENABLED` | `true` | Signed manifests for fired artifacts and the `/api/provenance/*` endpoints. **On by default since 1.7** (#1929): `/setup` generates a signing key unless `KILN_PROVENANCE_KEY_FILE` (or `KILN_PROVENANCE_PRIVATE_KEY`) supplies one, and an ML-DSA-65 key for the second signature unless `KILN_PROVENANCE_ML_DSA_KEY_FILE` does. An install with no key serves its artifacts `unsigned` with a console banner rather than refusing them. Set to `false`/`0`/`no`/`off` to produce no manifest and `404` every provenance endpoint. Parsed by the shared [on/off rules](#boolean-variables), so an unrecognized value keeps the default and warns. Ignored under `MIX_ENV=test`. See [provenance.md](provenance.md). | [`config/runtime/feature_gates.exs:34`](../config/runtime/feature_gates.exs#L34) |
| `KILN_FEDERATION_ENABLED` | `false` | Set to `true`/`1`/`yes`/`on` to let sites on this deployment be followed from Mastodon and other fediverse servers (#491). This is the **deployment** half of a two-part gate: with it unset, every federation route `404`s no matter what a site admin enabled. Turning it on means the server signs and POSTs to hosts chosen by strangers who followed a site, indefinitely and unattended — if your egress policy forbids that, leave it alone, since no tenant admin can override it. A site still opts in individually (`mix kiln.federation enable`). Parsed by the shared [on/off rules](#boolean-variables). Ignored under `MIX_ENV=test`. See [federation.md](federation.md). | [`config/runtime/feature_gates.exs:46`](../config/runtime/feature_gates.exs#L46) |
| `KILN_EXPERIMENTS_ENABLED` | `false` | Set to `true`/`1`/`yes`/`on` to serve A/B content experiments (#499). OFF by default, and the deployment gets a say because a page under a running experiment is served `private, no-store` — with the usual `public, max-age=60` a CDN would cache one arm and hand it to every visitor, which is a 100/0 split reported as 50/50. No visitor is tracked unless you also set `KILN_EXPERIMENTS_STICKY` below: on-site assignment is stateless and headless callers supply their own `?variant_key=`. Parsed by the shared [on/off rules](#boolean-variables). Ignored under `MIX_ENV=test`. See [content-experiments-plan.md](content-experiments-plan.md). | [`config/runtime/feature_gates.exs:56`](../config/runtime/feature_gates.exs#L56) |
| `KILN_EXPERIMENTS_STICKY` | `false` | Set to `true`/`1`/`yes`/`on` to keep a visitor in the same A/B arm across page loads (#984). **This is the one switch that puts a cookie on visitors**, so it is deliberately separate from `KILN_EXPERIMENTS_ENABLED` rather than implied by it. What is stored is a *bucket* — one integer in `0..99`, shared by a crowd, joined to nothing server-side — plus, for a goal that converts on a later page (`content_view`, `funnel_completion`), a second cookie `_kiln_ab_x` naming the arm the visitor was shown (up to 4, each cleared the moment it converts) — the weaker of the two claims, since a combination of arms starts to narrow a visitor down. Both are `__Host-`-prefixed wherever your cookies are `Secure`, and are only minted on a page actually under experiment. Whether your regime wants consent for it is your call; see [data-flows.md](data-flows.md#sticky-assignment-cookie-984). Parsed by the shared [on/off rules](#boolean-variables). | [`config/runtime/feature_gates.exs:66`](../config/runtime/feature_gates.exs#L66) |
| `KILN_EXPERIMENTS_STICKY_DAYS` | `30` | Lifetime of the sticky cookies above, in days. Long enough to outlive the experiment a visitor is in, short enough not to be a standing marker — a year is the reflex default and would be one. A non-positive or unparseable value warns and keeps the default. | [`config/runtime/feature_gates.exs:72`](../config/runtime/feature_gates.exs#L72) |
| `KILN_PROVENANCE_SIGNER` | `:site_name` | Human-readable signer identity recorded in every manifest a consumer verifies — part of what the deployment publicly asserts about its content (#644). Unset falls back to the site name (which a released image can already set), so it is lower stakes than the three above; set it only to override the claim's signer without a rebuild. A blank value counts as unset. Ignored under `MIX_ENV=test`. | [`config/runtime/provenance_claims.exs:27`](../config/runtime/provenance_claims.exs#L27) |
| `KILN_PROVENANCE_ORIGIN` | `:public_base_url` | Origin URL recorded in the manifest claim (#644). Unset falls back to the deployment's public base URL — `PUBLIC_BASE_URL`, else `https://<PHX_HOST>` (#1833); set it only to record a different origin. A blank value counts as unset. Ignored under `MIX_ENV=test`. | [`config/runtime/provenance_claims.exs:33`](../config/runtime/provenance_claims.exs#L33) |
| `KILN_PROVENANCE_AI_DISCLOSURE` | `human` | Default AI-generation disclosure embedded when a document declares none (an editor can override per-document via `custom_fields["ai_disclosure"]`; if that field is private, the manifest carries no disclosure). One of `human`/`ai_assisted`/`ai_generated` (case-insensitive). **An unrecognized value warns and keeps the default** rather than being coerced — it rides into a signed claim, so a typo must not silently rewrite what the deployment asserts (#644). A blank value counts as unset. Ignored under `MIX_ENV=test`. | [`config/runtime/provenance_claims.exs:54`](../config/runtime/provenance_claims.exs#L54) |

> **Rotating the signing key.** Verification resolves the key named by each
> signature's `key_id`, so pre-rotation anchors and manifests keep verifying —
> **once** the outgoing key's public half is registered
> (`KILN_PROVENANCE_RETIRED_KEY_FILES`, or `retired_keys` in source).
> Register it **before** destroying the
> outgoing private half: until it is registered, those signatures resolve to
> `{:error, {:unknown_key_id, …}}`, and with the private half gone there is no
> way to re-derive the public one. Order matters — export the public half,
> point the var at it, restart, confirm an old anchor still verifies, and only
> then destroy the private key. See
> [`KilnCMS.Provenance.KeyRegistry`](../lib/kiln_cms/provenance/key_registry.ex).
> Rotation keeps the old key trusted. To stop trusting a key, list its id in
> `KILN_PROVENANCE_REVOKED_KEY_IDS` instead. None of this is needed for the
> ML-DSA-65 key Kiln generated: a platform admin
> [rotates it in the console](provenance.md#rotate-the-generated-ml-dsa-65-key),
> and it stays registered by itself.

### governance checkpoint witness (#666)

Anchors make a document's history tamper-evident against everything except
**truncation**: delete its newest anchors and the surviving prefix still
verifies, because nothing inside the document says how many there were. A
*checkpoint* is the statement from outside — a signed, org-wide commitment to
every document's head anchor, minted on a schedule and published to a sink the
database credentials do not own. See
[`KilnCMS.Governance.Checkpoint`](../lib/kiln_cms/governance/checkpoint.ex) and
[`KilnCMS.Governance.Witness`](../lib/kiln_cms/governance/witness.ex).

| Variable | Default | Purpose | Where it's read |
|----------|---------|---------|-----------------|
| `KILN_GOVERNANCE_WITNESS` | `none` | Where checkpoints are published: `none`, `file`, `s3`, or `http`. `none` keeps the commitment in the database, which still catches an attacker who deletes anchors and forgets `chain_checkpoints` — and does not survive one who remembers, so it is not the property the feature claims. An unrecognized value keeps `none` and warns on stderr; note that is the **weaker** side, so the warning is the only signal a typo left you unwitnessed. Ignored under `MIX_ENV=test`. | [`config/runtime.exs`](../config/runtime.exs) |
| `KILN_GOVERNANCE_WITNESS_DIR` | unset | Directory for the `file` adapter. Files are created exclusively, so a checkpoint is never overwritten. Point it at something the application user cannot unlink from — an append-only mount, a WORM volume, a spool an off-host agent drains — or it buys distance rather than the property. | [`config/runtime.exs`](../config/runtime.exs) |
| `KILN_GOVERNANCE_WITNESS_BUCKET` | unset | Bucket for the `s3` adapter. **Use a different bucket from media storage**, which is request-path writable and public-read by design. Objects are written with `If-None-Match: *`, so a re-publish cannot silently replace one; pair that with Object Lock in compliance mode, or a policy denying `s3:DeleteObject` to the application's principal, or the object is as deletable as the row. | [`config/runtime.exs`](../config/runtime.exs) |
| `KILN_GOVERNANCE_WITNESS_PREFIX` | `""` | Key prefix inside that bucket. | [`config/runtime.exs`](../config/runtime.exs) |
| `KILN_GOVERNANCE_WITNESS_URL` | unset | Base URL for the `http` adapter — a transparency log, or a thin shim in front of one. Listings are followed across pages (`Link: rel="next"`, or a `{"keys": [], "next": ""}` body) — a log that pages and says nothing about the rest would report the sink as smaller than it is, and for this audit "smaller" reads as *no missing rows*. Kiln `POST`s each checkpoint to `<url>/<key>` with `If-None-Match: *` and requires a **`201`**: a `2xx` that is not a create is refused, because a service that silently replaces an object answers `200` and looks exactly like one that appended. Overwrite protection still has to come from the log itself; the status check is a guard against a shim that forgot — and note a log answering `200` (RFC 6962 `add-chain`) or `202` (queued) needs that shim, or nothing publishes. | [`config/runtime.exs`](../config/runtime.exs) |
| `KILN_GOVERNANCE_WITNESS_TOKEN` | unset | Bearer token for that endpoint. Read through `KilnCMS.Keys`' env provider, so it can be pointed at a file or a secret manager by configuring `:token` as a provider tuple instead. Unset means no `Authorization` header — an unresolvable token sends none rather than the string `"nil"`. | [`config/runtime.exs`](../config/runtime.exs) |
| `KILN_GOVERNANCE_CHECKPOINT_CRON` | `40 3 * * *` | Oban cron expression for the checkpoint run. **This is a security parameter, not a performance one**: anchors minted since the last checkpoint are not yet witnessed, so the window in which a chain can be truncated undetected is exactly one interval. A regulated deployment sets `0 * * * *`. Set `config :kiln_cms, :governance_checkpoint_cron, false` in source to drive it from an external scheduler instead. | [`config/runtime.exs`](../config/runtime.exs) |

> **Publishing is only half of it.** A checkpoint nobody reads back is a file.
> `mix kiln.audit.checkpoint --audit` re-fetches every published checkpoint and
> diffs it against the database row, so a deleted or rewritten `chain_checkpoints`
> is visible. Run it from a host the application does not control, on
> credentials that can read the sink and not write it — an audit run by the same
> role that writes the checkpoints only establishes that a system agrees with
> itself.

> **Unsigned deployments.** With no `KILN_PROVENANCE_PRIVATE_KEY`, a checkpoint's
> root and links are ordinary columns an attacker can recompute, and every
> verdict is floored to `:unsigned` regardless. The structural checks still run
> and still report, so a truncation is still *named* — but treat it as advisory:
> it raises the cost of a forgery, it does not attest anything. Configure a
> signing key before relying on any of this.

### upstream update check

The admin system page (`/editor/system`) reports whether a newer Kiln release
exists. The check is made only when an admin opens the page, or when a
platform admin opens **Security posture** (`/editor/security-posture`) while
no answer is cached; that page starts the same check in the background and
does not wait for it. It asks in two
legs (#1877): first the **release feed on kilncms.dev** — the public
published-entries API every Kiln serves, filtered to its `release` entries —
and, only if that fails in any way, the **GitHub releases API**. An outage of
kilncms.dev therefore only changes where the answer comes from. Results are
cached for 24 hours (15 minutes when both legs failed) and manual re-checks
are floored at one per minute. See [`docs/releasing.md`](releasing.md) and
[`Kiln.Updates`](../lib/kiln/updates.ex).

**What is sent.** Each request is an unauthenticated GET with a bare `KilnCMS`
user-agent: no version, no host name, no instance identifier, no cookie or
credential. The feed request's only query parameters are its fixed type
filter, field list and page size
(`?filter[type_name]=release&fields[entry]=custom_fields&page[limit]=100`);
the GitHub request has none. Nothing about this deployment is disclosed
beyond the IP address the request comes from.

**kilncms.dev keeps no client IPs for the feed route.** The application does
not log the client address for that route, and keeps it off any error report
(`KilnCMSWeb.SentryScrubber`); the reverse proxy in front of kilncms.dev is
configured not to log it either. GitHub's own logging of the fallback request
is GitHub's.

**To opt out**, set `KILN_UPDATE_CHECK=false`: no request is made to either
service, and the page reports the running version and the update command
without the comparison. To keep the check but skip kilncms.dev, set
`KILN_UPDATE_FEED_URL=false` (GitHub only).

**This and the [plugin health check](#plugin-health-check-2244) are the
outbound integrations about Kiln itself that are on by default.** Unlike
Meilisearch, S3, Unsplash and mail, they need no credential to work, so there
is no unset-secret that implicitly disables them. Set `KILN_UPDATE_CHECK=false` if
your deployment must make no third-party requests at all: it turns off both,
unless `KILN_PLUGIN_HEALTH_CHECK` is set. It does not stop the other calls a
default install makes, among them the search engines' published crawler IP
lists, fetched on a schedule (`KILN_CRAWLER_RANGES=false`), and the
[breached-password check](#breached-password-check-2240)
(`BREACHED_PASSWORD_CHECK=false`); see
[Outbound calls made by default](system-requirements.md#outbound-calls-made-by-default)
for the full list and each switch.

**If you run a fork, set `KILN_UPDATE_REPO`.** The default compares this build
against `The-Verscienta/kiln_cms`, which for a fork is an answer about someone
else's code — and the failure is silent in the direction that matters: a fork
ahead of upstream compares as newer, so the page reports "Up to date"
indefinitely and the fork's own security releases never surface.

Setting `KILN_UPDATE_REPO` (to anything but the canonical repo) or
`KILN_UPDATE_RELEASES_URL` also stops the kilncms.dev feed from being asked,
since it describes upstream's releases: a fork or an internal mirror goes
straight to its own endpoint. A fork that publishes its own `release` entries
on its own Kiln site opts back in by setting `KILN_UPDATE_FEED_URL` to that
site's feed.

`GIT_SHA` and `BUILD_DATE` are Docker **build args**, not runtime variables —
the Dockerfile records them as `KILN_GIT_SHA` / `KILN_BUILD_DATE` so a running
instance can name the commit it was built from. Without `GIT_SHA` it takes the
`SOURCE_COMMIT` build arg, which Coolify passes when the app's **Include Source
Commit in Build** setting is on. Omitting them is harmless; the page then
reports the version alone.

| Variable | Default | Purpose | Where it's read |
|----------|---------|---------|-----------------|
| `KILN_UPDATE_CHECK` | enabled | Set to an off-spelling for an instance that must make no outbound requests: neither the kilncms.dev feed nor GitHub is asked, the core's security notices check is off, and the plugin health check is off too unless `KILN_PLUGIN_HEALTH_CHECK` is set. | [`config/runtime/updates.exs:43`](../config/runtime/updates.exs#L43) |
| `KILN_UPDATE_REPO` | `The-Verscienta/kiln_cms` | The `owner/name` this build compares itself against. **Forks must set this.** Left at the default, a fork is told about upstream's releases — and a fork *ahead* of upstream compares as newer, so the page reports "Up to date" forever and the fork's own security releases never surface. A value that isn't `owner/name` is rejected, not ignored. | [`config/runtime/updates.exs:73`](../config/runtime/updates.exs#L73), [`Kiln.Updates`](../lib/kiln/updates.ex) |
| `KILN_UPDATE_RELEASES_URL` | derived from `KILN_UPDATE_REPO` | Full releases-API endpoint, for GitHub Enterprise or an internal mirror that can't reach `api.github.com`. Overrides the endpoint only — set `KILN_UPDATE_REPO` alongside it so the release link has a fallback. | [`config/runtime/updates.exs:79`](../config/runtime/updates.exs#L79), [`Kiln.Updates`](../lib/kiln/updates.ex) |
| `KILN_UPDATE_FEED_URL` | `https://kilncms.dev/api/json/entries/published`, only while `KILN_UPDATE_REPO` and `KILN_UPDATE_RELEASES_URL` are unset | The release feed tried before GitHub: a Kiln site's published-entries endpoint, read for its `release` entries (`custom_fields.version` etc.); Kiln adds the query. Sends only the bare `KilnCMS` user-agent and a fixed query — no version or instance identifier — and kilncms.dev keeps no client IPs for it. Any failure falls back to GitHub. An off-spelling (`false`, `off`, …) makes the check GitHub-only; blank means unset. A value that isn't an absolute http(s) URL is logged and the check uses GitHub. A fork sets this to its own site to use a feed at all — see above. | [`config/runtime/updates.exs:92`](../config/runtime/updates.exs#L92), [`Kiln.Updates`](../lib/kiln/updates.ex) |
| `KILN_PIN_PATH` | unset | Path to this project's pinned Kiln checkout (`kiln/upstream`, `upstream`, …). Display only: the update page prefixes its `mix kiln.update` command with a matching `cd`. Unset by default because the pin's path is a downstream choice — see [`projects/README.md`](https://github.com/The-Verscienta/kiln_cms/blob/main/projects/README.md). | [`config/runtime/updates.exs:56`](../config/runtime/updates.exs#L56), [`Kiln.Updates`](../lib/kiln/updates.ex) |
| `KILN_GIT_SHA` | unset | Commit the image was built from. Set via `--build-arg GIT_SHA`, else `--build-arg SOURCE_COMMIT` (what Coolify passes). | [`Kiln.Version`](../lib/kiln/version.ex) |
| `KILN_BUILD_DATE` | unset | ISO-8601 UTC build timestamp. Set via `--build-arg BUILD_DATE`. | [`Kiln.Version`](../lib/kiln/version.ex) |

### plugin health check (#2244)

**Operations → System → Plugins** and the **Installed plugins** line of
Security posture say whether each plugin built into this release still
checks out: its package against hex.pm, security notices that cover the
installed version, retired or long-unreleased packages, and its
`kiln_plugin` requirement ([how to read it](security-posture.md#check-your-installed-plugins)).
It is on by default although it tells hex.pm which plugins this server runs;
[ADR 0032](decisions/0032-a-default-on-check-that-tells-a-third-party-about-the-installation-follows-the-update-check-switch.md)
records the terms that allow it.

**When it asks.** Only when a platform admin opens System, or Security
posture with nothing cached, selects **Check plugins now**, or calls
[`POST /api/security/plugin-health/check`](api.md#start-a-plugin-health-check)
(those two share one floor: at most one forced round a minute per node), and
only when some plugin comes from Hex, git or a path. A
deployment whose plugins are all built from `projects/`, or that has none,
makes no request for this check. The security notices feed is shared with
the core's own notices check, which asks it on the same pages (and on
System's **Check now**) whatever plugins are installed, while
`KILN_UPDATE_CHECK` is on. The answer is cached on each node for 24 hours (15 minutes
after a failed request) and dies with the VM: nothing is stored, nothing is
scheduled, and nothing is asked at boot.

**What is sent.** Unauthenticated GETs through `KilnCMS.SafeFetch`, with the
bare `KilnCMS` user-agent:

- for each plugin locked from hex.pm, `https://hex.pm/api/packages/<name>`
  and `https://hex.pm/api/packages/<name>/releases/<version>`. **These tell
  hex.pm the plugin's package name and version, from this server's IP.** It
  is the first request on by default that says something about the
  installation;
- one GET to the security notices feed (more if it pages, at most five
  pages, all on the configured URL's origin; a list longer than that reads
  as unknown), with a fixed type filter, field list and page size. It sends
  nothing about this installation.

**What the feed covers.** kilncms.dev publishes notices for Kiln and the
Kiln project's own plugins only. For a third-party plugin the notices are
the ones Hex lists on the installed release.

**Unknown is never OK.** A request that fails, times out or answers
something unreadable makes the plugins it concerns **Unknown**, never **OK**.

| Variable | Default | Purpose | Where it's read |
|----------|---------|---------|-----------------|
| `KILN_PLUGIN_HEALTH_CHECK` | follows `KILN_UPDATE_CHECK` | Turns the plugin health check on or off. Unset, it follows `KILN_UPDATE_CHECK`, so one switch still means "no outbound requests"; an explicit on- or off-spelling wins either way. Off, System shows "Plugin checks are off." and Security posture **Not applicable**, and [`GET /api/security/plugin-health`](api.md#plugin-health-monitoring) answers `state: "disabled"` with `checked_at: null` and `notices: "disabled"`, still listing every plugin (a plugin from hex.pm with `integrity.status` `disabled`); [`POST /api/security/plugin-health/check`](api.md#start-a-plugin-health-check) answers `202` with `state: "disabled"` and asks nothing; the local `kiln_plugin` requirement check still runs. It stops the hex.pm requests but not the security notices feed, which the core's own notices check (`core.security_notices`) still asks while `KILN_UPDATE_CHECK` is on; turn that off with `KILN_SECURITY_NOTICES_URL=false`. `mix kiln.plugins.list --health` asks even when this is off. | [`config/runtime/updates.exs:117`](../config/runtime/updates.exs#L117), [`Kiln.Plugins.Health`](../lib/kiln/plugins/health.ex) |
| `KILN_SECURITY_NOTICES_URL` | `https://kilncms.dev/api/json/entries/published`, only while the update check's feed is kilncms.dev's | A Kiln site's published-entries endpoint, read for its `security_notice` entries; Kiln adds the query. One fetch and one cache serve both the plugin health check and the core's notices check ([Security notices for Kiln](security-posture.md#security-notices-for-kiln)). Unset, kilncms.dev's feed is asked only while `KILN_UPDATE_FEED_URL` resolves to it: a fork (`KILN_UPDATE_REPO`), a mirror (`KILN_UPDATE_RELEASES_URL`), `KILN_UPDATE_FEED_URL=false`, or a feed pointed at another site asks no notices feed. An off-spelling turns the notices leg off (Hex's own advisories are still read); blank means unset. A value that isn't an absolute http(s) URL is logged ("KILN_SECURITY_NOTICES_URL is not an absolute http(s) URL; security notices are unknown."), the core's notices check reads **Unknown**, and no Hex, git or path plugin can then read OK (each is unknown unless something else already fails or warns). A mirror on a private or loopback address is refused by `SafeFetch`, with the same result. Setting this turns neither check on. | [`config/runtime/updates.exs:128`](../config/runtime/updates.exs#L128), [`Kiln.SecurityNotices`](../lib/kiln/security_notices.ex) |
| `KILN_PLUGIN_STALE_MONTHS` | `24` | Months without any release of the package on Hex after which a plugin warns "No recent release". A positive integer ([count variables](#count-variables)). | [`config/runtime/updates.exs:142`](../config/runtime/updates.exs#L142), [`Kiln.Plugins.Health`](../lib/kiln/plugins/health.ex) |

`config :kiln_cms, Kiln.Plugins.Health` also takes `hex_api_url` (default
`"https://hex.pm/api"`) and `req_options` (passed to the HTTP client for the
hex.pm requests; a test seam). The notices feed has its own key,
`config :kiln_cms, Kiln.SecurityNotices`: `url` (what
`KILN_SECURITY_NOTICES_URL` sets; `false` turns it off), `type` (the content
type the feed is filtered on, default `"security_notice"`) and `req_options`
(for the HTTP client). `type` and `req_options` have no environment
variable. The `notices_url` and `notices_type` keys under
`Kiln.Plugins.Health` are no longer read.

### referrer attribution (#619)

Coarse "where did readers come from" categories (`direct` / `internal` /
`search` / `social` / `other`) per content item per UTC day — never a raw
referrer URL or host. Off by default; enabling requires no rebuild. See
[`docs/advanced-analytics-plan.md`](advanced-analytics-plan.md) and
[`docs/data-flows.md`](data-flows.md).

| Variable | Default | Purpose | Where it's read |
|----------|---------|---------|-----------------|
| `KILN_ANALYTICS_REFERRERS` | disabled | Enable recording classified referrer buckets (`KilnCMS.Analytics.ReferrerDay`). Turning it back off stops new writes and hides the dashboard breakdown/export columns, but does **not** delete buckets already recorded — those age out on the normal retention purge like any other bucket. | [`config/runtime/analytics.exs:20`](../config/runtime/analytics.exs#L20) |
| `KILN_ANALYTICS_LOW_COUNT_THRESHOLD` | `5` | Below this many hits in one content item's one day, the export renders a referrer category as `"< n"` rather than an exact number — a very small count can describe a single visitor's arrival. A second category is also rendered as `hidden` whenever any is naturally low, so that a single `"< n"` is not the sole unknown among four exact numbers (#620, #777); `hidden` is not `"< n"`, since a complementary-suppressed count can be at or above the threshold. The partner is the **largest** of the others, which is what makes the residual split many ways instead of one (#1073) — so raising this hides bigger categories, not just more of them. Where no partner makes the split ambiguous to a reader who knows this rule — a handful of views with four genuine zeros, or two low counts beside categories at the threshold (#2752) — the **whole breakdown** is hidden, zeros included, because a published `0` is one unknown removed from an equation that has only one. That is the exactness this gives up: on the lowest-traffic days the breakdown says nothing at all. A breakdown of no more views than there are sources, with views in all of them but at most one, each below the threshold, is also hidden whole, so that an all-hidden breakdown is never the only one for its view total and every source in it could hold more than one count (#2981; the rule was found by an exhaustive search over thresholds 2–20 and totals up to 50; the committed re-run, `mix test --only slow_sweep test/kiln_cms/analytics/referrer_suppression_test.exs` (excluded from the default suite), covers four to six categories and totals up to 40, 30 and 20, not the full 50). That protects each item-day breakdown on its own, and nothing wider is decided this way (#2989): every figure on the dashboard (an item's bar over the range, the site-wide chart) is derived from those per-day figures, as their sum when every day shows the category as a number and `hidden` otherwise, so two figures of overlapping traffic can't be subtracted to recover a suppressed count. The dashboard therefore never shows `"< n"`, and one quiet day hides a category for the whole range. Only completed UTC days are published, on the dashboard and in the export, so today's arrivals appear tomorrow. How the rule was found and what it is judged against: [ADR 0075](decisions/0075-a-referrer-suppression-rule-is-found-by-enumeration-and-judged-per-breakdown-against-a-reader-who-knows-it.md); why wider figures are derived: [ADR 0080](decisions/0080-a-referrer-figure-wider-than-one-item-day-is-derived-from-the-per-day-displays-and-only-completed-days-are-published.md). Must be a positive integer; an unparseable or non-positive value keeps the default and warns rather than being interpreted (e.g. `0`, which would silently disable suppression). | [`config/runtime/analytics.exs:39`](../config/runtime/analytics.exs#L39) |

### breached-password check (#2240)

When someone sets a password (register, change, reset, first-run setup) it is
looked up against the [Have I Been Pwned](https://haveibeenpwned.com/API/v3#PwnedPasswords)
range API by k-anonymity: only the first five characters of its SHA-1 leave the
server. See [account-administration.md](account-administration.md#breached-passwords)
for what each policy does, [threat-model.md](threat-model.md) for the limits and
[ADR 0031](decisions/0031-the-breached-password-check-calls-a-third-party-by-default-and-fails-open.md)
for why it is on by default and fails open. `KILN_UPDATE_CHECK=false` does not
turn it off; only `BREACHED_PASSWORD_CHECK=false` stops the outbound call for the
whole deployment, including the optional lookup at an administrator's sign-in
(#2407). That lookup's deadline is application config, not an environment
variable: `config :kiln_cms, KilnCMS.Accounts.BreachedPassword,
sign_in_deadline: 1_500` (milliseconds).

| Variable | Default | Purpose | Where it's read |
|----------|---------|---------|-----------------|
| `BREACHED_PASSWORD_CHECK` | on | The deployment-wide kill switch. `false` (any off-spelling, see [On/off variables](#boolean-variables)) means **no outbound call is ever made**, whatever any site's policy says; use it for an air-gapped deployment. The Password policy page then shows that the check is switched off. Unset or unreadable leaves the check on. Read in every environment; the test and E2E configs set it off themselves. | [`config/runtime/console.exs:56`](../config/runtime/console.exs#L56) |
| `BREACHED_PASSWORD_POLICY` | `warn` | The operator default (`off`, `warn` or `block`) for a site that has not saved its own policy at **Sign-in & access → Password policy**. A site's saved choice always wins. It also counts for such a site when one of its administrators sets a password on another site, since an administrator is held to the strictest policy of every site they administer (#2408). `block` only ever refuses an administrator's password; editors and viewers are warned. An unrecognized value is ignored with a boot warning and `warn` stays. Skipped in `:test`. | [`config/runtime/console.exs:64`](../config/runtime/console.exs#L64) |

### admin allowlist (#2248)

A site admin can restrict the console and every sign-in route to listed
networks at **Sign-in & access → Admin allowlist**; see
[admin-allowlist.md](admin-allowlist.md). The list is the site's setting, with
no variable for it. This is the operator's emergency switch for when a list has
locked every admin out and `bin/kiln_cms rpc` cannot be run.

| Variable | Default | Purpose | Where it's read |
|----------|---------|---------|-----------------|
| `KILN_ADMIN_ALLOWLIST_DISABLED` | off | `1` (any on-spelling, see [On/off variables](#boolean-variables)) stops this node enforcing **any** site's admin allowlist after a restart: the console and sign-in are open to every network. The lists stay saved and can still be edited, the allowlist page shows a banner saying the server is not enforcing it, and the boot log warns (`admin_allowlist_disabled`). It is not recorded in any site's security log. Set it on every node, fix the list, then unset it and restart. Prefer `bin/kiln_cms rpc 'KilnCMS.Release.admin_allowlist(clear: true)'`, which is per site and recorded ([Recovering from a lock-out](admin-allowlist.md#recovering-from-a-lock-out)). Skipped in `:test`. | [`config/runtime/console.exs:78`](../config/runtime/console.exs#L78) |

### human verification (#2249)

An adaptive human-verification check (Cloudflare Turnstile, Google reCAPTCHA
v2, or a plugin's provider) on password sign-in and registration, and an
opt-in check on public forms;
see [human-verification.md](human-verification.md). **Off until
`CHALLENGE_PROVIDER`, `CHALLENGE_SITE_KEY` and a secret are all set**; nothing
here is required. For sign-in and registration these are the only settings, and
they are deployment-wide. For public forms a site admin chooses, form by form,
whether a form asks ([Public forms](human-verification.md#public-forms)), and
may use the site's own provider and keys at `/editor/human-verification`
(#2505), with or without any set here
([A site's own keys](human-verification.md#a-sites-own-keys)). The thresholds
and timeouts are Elixir config only
([Thresholds and timeouts](human-verification.md#thresholds-and-timeouts)).

| Variable | Default | Purpose | Where it's read |
|----------|---------|---------|-----------------|
| `CHALLENGE_PROVIDER` | unset (off) | The provider's id: `turnstile` (recommended), `recaptcha` (v2 checkbox keys only) or an installed plugin's provider ([Choose a provider](human-verification.md#choose-a-provider)). Trimmed and lowercased. A value that is not an id (a lowercase letter, then up to 31 of `a-z`, `0-9`, `_`) is ignored with a boot warning; an id no installed provider answers to, or a plugin provider that fails the provider contract, leaves challenges off with a boot warning that names the installed ids. `mix kiln.plugins.doctor` checks the value when it is set in its environment. A plugin's provider named here is also offered to sites for [their own keys](human-verification.md#what-an-operator-controls), whether or not a site key and secret are set here; naming another later leaves the forms of a site that picked it holding their entries. Skipped in `:test`. | [`config/runtime/console.exs:107`](../config/runtime/console.exs#L107) |
| `CHALLENGE_SITE_KEY` | unset | The provider's public site key: the Turnstile widget's, or the reCAPTCHA v2 checkbox key's. With a provider set and this missing, nothing is required and the log says so (at most once a minute per node). Skipped in `:test`. | [`config/runtime/console.exs:122`](../config/runtime/console.exs#L122) |
| `CHALLENGE_SECRET_KEY` | unset | The provider's secret key, read only when a token is verified and never logged. Leading and trailing whitespace is trimmed. A wrong value is not caught at boot. As Cloudflare and Google answer one today, every check is then refused, so nobody who must pass one can sign in, register or send a form ([the exception](human-verification.md#when-nothing-has-seen-the-provider-fail-yet)). With Turnstile each node logs "the provider says the secret key is wrong" (at most once a minute). Google answers a wrong secret like a bad token, so with reCAPTCHA each node logs a warning naming `CHALLENGE_SECRET_KEY` (at most once in 5 minutes) when Google refused every one of at least 20 checks it answered in a 5-minute window (#2508). | [`config/config.exs:1048`](../config/config.exs#L1048) |
| `CHALLENGE_SECRET_KEY_FILE` | unset | Path to a file holding the secret, for a mounted secret. Wins over `CHALLENGE_SECRET_KEY`. Only the path is checked at boot; a file that cannot be read when a token is verified counts as the provider being unavailable, not as challenges off. If that is because the node has no file descriptor or memory left, the server [could not run the check](human-verification.md#when-this-server-cannot-run-the-check) instead. Skipped in `:test`. | [`config/runtime/console.exs:127`](../config/runtime/console.exs#L127) |
| `CHALLENGE_SIGN_IN` | `adaptive` | `off` or `adaptive`. `adaptive` asks for a check once an email address has had 3 attempts, or an IP address 5 failed sign-ins, in 15 minutes, and on `/sign-in` while the visitor's network or the whole installation is past the failed sign-in thresholds, unless the browser signed in to that account before ([Who sees a check](human-verification.md#who-sees-a-check-and-when)). Passkeys, magic links, reset, two-factor and SSO are never challenged. An unrecognized value keeps the default with a boot warning. Skipped in `:test`. | [`config/runtime/console.exs:132`](../config/runtime/console.exs#L132) |
| `CHALLENGE_REGISTRATION` | `adaptive` | `off`, `adaptive` (a check once an IP address has made 2 registration attempts in an hour) or `always` (every registration; every visitor to the registration form then loads the provider's script). An unrecognized value keeps the default with a boot warning. Skipped in `:test`. | [`config/runtime/console.exs:137`](../config/runtime/console.exs#L137) |
| `CHALLENGE_API_SIGN_IN` | off (to change) | On (any on-spelling, see [On/off variables](#boolean-variables)) also challenges `POST /api/auth/sign_in`: `401` `challenge_required` / `challenge_failed` with the widget's details in `meta`, `503` `challenge_unavailable`. It is then asked per address and client (3 attempts), per address in all (10), per client address (5 failures) and, for IPv6 clients, per `/56` network; never for installation-wide pressure. Off, that endpoint is never challenged and its contract is unchanged. Turn it on only when every client can draw the widget ([For API clients](human-verification.md#for-api-clients)). **The default is deprecated:** the next major release (2.0.0, not before 2027-06-17) challenges the endpoint by default whenever a provider is usable. Until then, leaving it unset with a usable provider logs a boot warning and makes the **Human verification** posture check say **Review**; set `true` or `false` explicitly. An unrecognized value is ignored, keeps it off, warns at boot and is named by the posture check. Skipped in `:test`. | [`config/runtime/console.exs:147`](../config/runtime/console.exs#L147) |
| `CHALLENGE_HOSTNAMES` | unset | Extra hostnames a token may have been solved on, separated by spaces or commas, matched case-insensitively. Every host the deployment serves (the canonical host, the console host, every site's subdomain, custom domain and console host) is accepted already, so most deployments never set this. On a form that uses the site's own keys, only that site's hosts and the ones listed here count ([Which hostnames count](human-verification.md#which-hostnames-count)); a site admin cannot add one. The request's own `Host` header never counts. Skipped in `:test`. | [`config/runtime/console.exs:142`](../config/runtime/console.exs#L142) |
| `KILN_CHALLENGE_DISABLED` | off | `1` (any on-spelling) is the kill switch: after a restart nothing is required anywhere, no widget is drawn (on the auth pages or on any form) and no page's Content-Security-Policy is widened. No form takes a file meanwhile (#2263), as with `CHALLENGE_FORMS=false`. The keys can stay set. Skipped in `:test`. | [`config/runtime/console.exs:151`](../config/runtime/console.exs#L151) |
| `CHALLENGE_FORMS` | on | Whether a public form may ask for a check at all. Each form opts in on its own (off by default, in the form builder's **General** tab). Off (`false`, or any off-spelling, see [On/off variables](#boolean-variables)) makes every form behave as if its check were off, after a restart, without changing any form's setting; site admins cannot switch one on meanwhile. No form takes a file meanwhile (#2263): a file is read only after a passed check, so optional file fields are not shown and a form with a required one is closed ([Take a file on a form](forms.md#take-a-file-on-a-form)). It is a ceiling on [sites' own keys](human-verification.md#a-sites-own-keys) too: off, they go unused and none can be added or changed, though a site admin can still turn the check off or remove them. On, a site admin can add a provider's script to their site's own form pages, even with no `CHALLENGE_PROVIDER` set here. A form needs a provider either way, set here or by its site, but not sign-in or registration. An unrecognized value keeps the default with a boot warning. Skipped in `:test`. | [`config/runtime/console.exs:158`](../config/runtime/console.exs#L158) |
| `KILN_SIGN_IN_INSTANCE_CHALLENGE` | on | While failed sign-ins across the whole installation are past the `sign_in_velocity` alert's thresholds (50 unresolved email addresses or 500 failures in a 15-minute window, in the current window or the one before), every password sign-in on `/sign-in` needs the human-verification check, except from a browser whose known-device cookie vouches for the address typed ([Installation-wide pressure](human-verification.md#installation-wide-pressure)). Only with a usable provider and `CHALLENGE_SIGN_IN` not `off`; never on `POST /api/auth/sign_in`. Off (`false`, or any off-spelling, see [On/off variables](#boolean-variables)) keeps the event and the alert and asks no sign-in for it, after a restart. An unrecognized value keeps the default with a boot warning. Elixir config: `instance_challenge` on `KilnCMS.Accounts.SignInVelocity`. Skipped in `:test`. | [`config/runtime/console.exs:214`](../config/runtime/console.exs#L214) |

### environment indicator

A coloured strip across the top of every console page naming this deployment
(#469). A scrubbed staging clone keeps production's content *and* branding, so
the two consoles are otherwise byte-for-byte identical — which is what invites
"I edited the wrong environment".

**Unset means no strip**, so production stays clean with nothing configured. It
is the environment you recognise by the absence of a label; staging and
development are the ones that set these.

| Variable | Default | Purpose | Where it's read |
|----------|---------|---------|-----------------|
| `KILN_ENV_LABEL` | unset | The name shown in the strip (`staging`, `dev`, `qa`). Unset ⇒ no strip at all. | [`KilnCMS.Environment`](../lib/kiln_cms/environment.ex) |
| `KILN_ENV_COLOR` | `warning` | Which design-kit tone to render it in: `warning`, `error`, `info`, `success`. **A tone name, not a hex** — the kit pairs each tone with an `-ink` text token chosen to clear WCAG contrast against that tone's tint, and a supplied colour would take the tint while keeping ink picked for a different one. An unrecognized name logs a warning and falls back to `warning`. | [`KilnCMS.Environment`](../lib/kiln_cms/environment.ex) |

`mix kiln.staging.scrub` and `scripts/staging.sh up` both close with a reminder
to set this. Neither can set it: the scrub runs as a throwaway process against a
remote `DATABASE_URL`, not inside the application that will serve the clone.

A demo deployment (below) is labelled `demo` when `KILN_ENV_LABEL` is unset, and
its strip also says when the next reset is due.

### demo mode

A public "try the editor" instance that resets to a golden snapshot on a
schedule. **Hard off by default.** Every reset also refuses unless the database
name and `PHX_HOST` both contain `demo` and the snapshot was dumped from a demo
database, and none of those checks can be overridden. Demo mode also makes mail
inert (logged, not delivered) and switches federation off. See
[`demo-mode.md`](demo-mode.md).

| Variable | Default | Purpose | Where it's read |
|----------|---------|---------|-----------------|
| `KILN_DEMO_RESET` | unset | Enables demo mode. **A sentinel word, not a boolean**: only `confirm` (trimmed, any case) enables it, so `true` deliberately does *not*, and the on/off rules above do not apply. Any other value is refused with a warning, which also appears in the boot-time config warnings. | [`config/runtime/demo.exs:25`](../config/runtime/demo.exs#L25) |
| `KILN_DEMO_GOLDEN_PATH` | `$BACKUP_DIR/demo/golden.dump` | Where the golden snapshot lives. `KilnCMS.Demo.capture_golden!/1` writes it and every reset reads it. The deferred media deletes are logged in the same directory, so it needs a persistent volume writable by `nobody`. | [`config/runtime/demo.exs:28`](../config/runtime/demo.exs#L28) |
| `KILN_DEMO_RESET_CRON` | `0 * * * *` (hourly) | When the reset runs. Blank means the default. `false` keeps demo mode on but drops the schedule, so resets only run by hand. An invalid expression costs the schedule, not the boot. | [`config/runtime/demo.exs:37`](../config/runtime/demo.exs#L37) |

### seeding and staging

Not read at boot: these are consumed by a seed script and by the staging-scrub
task, so they matter only for the command that reads them.

| Variable | Default | Purpose | Where it's read |
|----------|---------|---------|-----------------|
| `ADMIN_EMAIL` | `admin@kiln.test` | Email of the admin user created by `mix run priv/repo/seeds.exs`. An existing account with this email keeps its role. On an instance that already has an admin, a new one is recorded in the security log and raises the `new_admin` alert (#3320). | [`priv/repo/seeds.exs:109`](../priv/repo/seeds.exs#L109) |
| `ADMIN_PASSWORD` | `kilnadmin123` | That user's password. **The default is a published credential** — override it for anything reachable from a network. | [`priv/repo/seeds.exs:110`](../priv/repo/seeds.exs#L110) |
| `EDITOR_EMAIL` | `editor@kiln.test` | Email of the seeded editor user. | [`priv/repo/seeds.exs:111`](../priv/repo/seeds.exs#L111) |
| `EDITOR_PASSWORD` | `kilneditor123` | That user's password; same caveat as `ADMIN_PASSWORD`. | [`priv/repo/seeds.exs:112`](../priv/repo/seeds.exs#L112) |
| `ALLOW_PROD_SEEDS` | unset | Lets the seed script run under `MIX_ENV=prod` at all. **A sentinel word, not a boolean**: only the literal `confirm` opts in, and even then the script refuses unless `ADMIN_PASSWORD` and `EDITOR_PASSWORD` are both overridden (#1651). A production site's first admin comes from `/setup`, not from here. | [`priv/repo/seeds.exs:21`](../priv/repo/seeds.exs#L21) |
| `KILN_STAGING_SCRUB` | unset | Authorizes the destructive scrub in a release (the Mix task uses `--yes`). **A sentinel word, not a boolean** — only the literal `confirm` authorizes it, so `true` deliberately does *not*, and the on/off rules above do not apply to this one. | [`KilnCMS.Staging`](../lib/kiln_cms/staging.ex#L75) |
| `KILN_STAGING_FORCE` | `false` | Skip the ephemeral-database-name check that stops a scrub from running against something that doesn't look like a clone. `scripts/staging.sh up` and `down` read it too, for the same check before they create or drop a database (#2722); it doesn't lift their requirement that `STAGING_DATABASE_URL` be a URL naming the database in its path ([staging-environments.md](staging-environments.md#what-up-and-down-check-before-they-create-or-drop)). This one **is** a boolean and follows the shared spellings, in the script as in the app — it previously matched the literal `1`, so `KILN_STAGING_FORCE=true` read as "not forced". | [`KilnCMS.Staging`](../lib/kiln_cms/staging.ex#L76) |
| `STAGING_ADMIN_EMAIL` | unset | Admin account minted in the scrubbed clone. Unset (with no `--admin-email`) ⇒ the scrub reports `staging admin: NONE` and **nobody can sign in to the clone**, since the scrub removes the real users. | [`KilnCMS.Staging`](../lib/kiln_cms/staging.ex#L78) |
| `STAGING_ADMIN_PASSWORD` | unset | That account's password. | [`KilnCMS.Staging`](../lib/kiln_cms/staging.ex#L79) |

See [staging-environments.md](staging-environments.md) for the full clone →
scrub → serve procedure.

`mix kiln.beta.round` (and `KilnCMS.Beta.provision!/1` in a release) reads two
more the same way: `KILN_BETA_ROUND`, a sentinel that confirms the run only
when it is `confirm` (trimmed, any case; the task's `--yes` does the same), and
`KILN_BETA_FORCE`, an on/off flag that skips the check that the database name
looks like a beta or staging one (the task's `--force`). See
[`KilnCMS.Beta`](../lib/kiln_cms/beta.ex#L79).

### image build (download retries, #2805)

Two more names are Docker **build args**, not runtime variables, so they
have no row here: pass them to `docker build` with `--build-arg`. They are
declared in the builder stage only, so the image you run carries neither,
and setting them at boot changes nothing.

- **`KILN_FETCH_ATTEMPTS`** (default `5`): how many times, in all, the build
  runs a step that failed on a release-asset download (each
  `mix deps.compile`, and the tailwind and esbuild installs) before failing.
  `1` turns the retries off. Any other failure, such as a compile error,
  still fails at once. Read by
  [`rel/docker/retry_download.sh:46`](../rel/docker/retry_download.sh#L46).
- **`KILN_FETCH_BACKOFF`** (default `15`): the first wait, in seconds, before
  such a step runs again; it doubles after each attempt (15, 30, 60, 120 by
  default, about 4 minutes in all). Read by
  [`rel/docker/retry_download.sh:47`](../rel/docker/retry_download.sh#L47).

Both must be whole numbers, or the first step that runs the script fails at
once with "retry_download.sh: KILN_FETCH_ATTEMPTS and KILN_FETCH_BACKOFF must
be whole numbers". Pass one only to change it: changing either rebuilds every
layer from the dependency compile on. See
[Building the image](deploy.md#building-the-image).

### Test / CI only

These are read by `config/test.exs` and `config/e2e.exs` and are not relevant to
production.

| Variable | Default | Purpose | Where it's read |
|----------|---------|---------|-----------------|
| `MIX_TEST_PARTITION` | unset | Suffix appended to the test database name for partitioned test runs — also what keeps two concurrent worktrees off the same database. Leave unset for `mix kiln.test.fast`. The runner assigns the number and two internal paths to its workers. `KILN_TEST_TMP` is the worker’s private temporary directory and `KILN_TEST_RUN_DIR` holds the run’s logs and profiles. | [`config/runtime.exs:223`](../config/runtime.exs#L223) |
| `KILN_STRICT_TEST` | unset | Set to an on-spelling (`true`/`1`/`yes`/`on`) to select the strict-tenancy CI leg: `:strict_tenancy` is flipped on so tenancy scoping compiles fail-closed, and the suite runs **only** the `strict_tenancy`-tagged tests. Uses the same spellings as every other flag in this document, via the standalone [`config/strict_test_flag.exs`](../config/strict_test_flag.exs) (#646) — it can't call `KilnCMS.Config.Env` directly because it's read in `config/test.exs`, which cannot call project modules. An unrecognized value stays non-strict **and warns on stderr**, like every other flag: without that the strict leg runs zero tests and exits 0, which is indistinguishable from never having invoked it. | [`config/test.exs:447`](../config/test.exs#L447) |
| `KILN_ML` | unset | Set to an on-spelling (`true`/`1`/`yes`/`on`) to put the optional ML stack — Bumblebee, Nx and EXLA — into the dependency tree (#1321). Unset, `mix deps.get` fetches 102 MB instead of 773 MB and skips a one-time 110 MB XLA archive download, because semantic search ships disabled. Read in `mix.exs` (it decides `deps/0`) and in `config/dev.exs` / `config/test.exs` (which point Nx at `EXLA.Backend` only when it is on), so like `KILN_STRICT_TEST` it goes through a standalone snippet — [`config/ml_flag.exs`](../config/ml_flag.exs) — that cannot call `KilnCMS.Config.Env`. It is a **build-time** flag: it must be set for `mix deps.get` and `mix compile`, and exporting it afterwards changes nothing on its own. `KilnCMS.Search.ML.available?/0` reports what actually compiled, and `mix kiln.ml.note` prints it. An unrecognized value stays off **and warns on stderr**. | [`config/ml_flag.exs:37`](../config/ml_flag.exs#L37) |
| `POSTGRES_USER` | `postgres` | E2E database user. | [`config/e2e.exs:28`](../config/e2e.exs#L28) |
| `POSTGRES_PASSWORD` | `postgres` | E2E database password. | [`config/e2e.exs:29`](../config/e2e.exs#L29) |
| `POSTGRES_HOST` | `localhost` | E2E database host. | [`config/e2e.exs:30`](../config/e2e.exs#L30) |
| `POSTGRES_DB` | `kiln_cms_e2e_<checkout dirname>` | E2E database name — partitioned per checkout by default (#1353) so sibling worktrees never share persistent E2E data. | [`config/e2e.exs:31`](../config/e2e.exs#L31) |

## How values are parsed

The shared rules behind the tables above — worth reading once, and
the reason a mistyped flag can no longer flip anything in either
direction.

### Boolean variables

Every boolean variable in this document is parsed by one shared function,
[`KilnCMS.Config.Env`](../lib/kiln_cms/config/env.ex), so the rules below hold
for all of them (`PHX_SERVER` is a partial exception — see its row):

* **Accepted spellings.** `true` / `1` / `yes` / `on` and `false` / `0` / `no` /
  `off`. Values are trimmed and lower-cased first, so `TRUE`, `On` and
  `" true "` all work.
* **Unset or blank** (`FOO=`, a common `.env` and `--env-file` artifact) means
  the variable was not set — the default in the table applies.
* **Anything else keeps the default and warns.** A misspelling is never
  *interpreted* — it cannot flip a flag in either direction. For the switches
  that default to on (`DATABASE_SSL`, `SMTP_TLS`, `SMTP_TLS_VERIFY`) that means
  a typo can no longer turn TLS off, which is the whole point of #606. For a
  switch that defaults to **off**, the flip side holds: a typo leaves it off, so
  if you set `KILN_AUDIT_ANCHOR_EVERY_WRITE` to turn signing *on*, the warning
  is the only signal that it didn't take.

#### Where that warning goes

Two places, because one of them is not enough (#634):

* **stderr, at boot.** Config providers run before `Logger` exists, so this is
  all that is available at the moment the value is read. In a release it lands
  in container stdout — `docker logs` — and is forwarded nowhere. If it scrolls
  past during a deploy it is gone.
* **`Logger`, once the application is up**, at `warning` level. Every
  unrecognized read is carried out of `config/runtime.exs` in
  `:kiln_cms, :config_warnings` and replayed as soon as observability is
  attached, so it goes through the normal logging pipeline — formatted,
  timestamped, and picked up by whatever collects the application's output.
* **Sentry**, as a `warning`-level message, when `SENTRY_DSN` is set. This is
  reported explicitly rather than left to the log line: Sentry's logger handler
  runs at `level: :error` with `capture_log_messages: false`, so a
  `Logger.warning` never reaches it. Issues are grouped per variable, so a flag
  that stays misspelled is one issue rather than a new one on every restart.

Only variables that hold a **flag**, a **count**, or a short constrained value
like an enum spelling or a colour go through this. Nothing here echoes a
credential; a variable carrying a secret is read elsewhere and its value is
never logged.

Until #607 each variable had its own parser, and two of them matched the raw
string: `DATABASE_SSL=True` silently gave you a **plaintext** Postgres
connection (#606), and `VISUAL_EDITING_ENABLED=False` left the bridge on.

### Count variables

The variables that hold a **positive integer** — `KILN_READING_TIME_WPM`,
`KILN_API_CACHE_MAX_AGE`, `KILN_API_CACHE_SWR`,
`KILN_ANALYTICS_LOW_COUNT_THRESHOLD`, `KILN_EXPERIMENTS_STICKY_DAYS`,
`BACKUP_KEEP_DAYS`, `BACKUP_STALE_AFTER_HOURS` and `KILN_PLUGIN_STALE_MONTHS`
— go through the same module,
as `Env.positive_integer/1` (#1009). Before that each had hand-rolled its own
`Integer.parse`, its own positivity check and its own warning.

* **Unset or blank** (including whitespace-only) means the variable was not set,
  exactly as for a flag — the default in the table applies, silently.
* **Zero and negatives are refused**, not read literally. Every one of these is
  a rate, a window or a retention, where `0` reads as "never" or "delete
  everything" rather than as "unset": `BACKUP_KEEP_DAYS=0` taken at face value
  would delete the backup it had just taken.
* **A partly-numeric value is refused, not truncated.** `BACKUP_KEEP_DAYS=7 days`
  keeps the default rather than quietly becoming 7 — the operator meant a week
  and would otherwise never learn the unit was wrong.
* **Anything above 2147483647 is refused** (#1091). Elixir integers have no
  upper bound, so without this a *digit* slip was accepted where a *letter* slip
  warned — `BACKUP_KEEP_DAYS=144444444444444` parsed cleanly into a
  four-billion-year retention. The ceiling is not a claim about a sensible
  value; every real one here is smaller by orders of magnitude, so what it
  catches is a typo.
* **Anything refused keeps the default and warns**, through all three sinks
  above. The count case is what #1009 added to that replay: the hand-rolled
  parsers wrote to stderr and stopped there, so a mistyped count reached neither
  `Logger` nor Sentry. The replayed line names the shape it wanted — a count is
  told to write a positive integer, not offered the boolean spellings.

### Fractional and list variables

The relevance-floor variables (#1936) go through the same module, on the same
terms: unset or blank means unset, anything refused keeps the default and warns
through all three sinks, and the warning names the shape wanted.

* **`Env.float_in/4`** reads a number within stated bounds —
  `SEARCH_SEMANTIC_MAX_DISTANCE` in `[0, 2]`, `SEARCH_KEYWORD_ANY_IDF_COVERAGE`
  and `SEARCH_TERM_GATE_MIN_SHARE` in `(0, 1]`. Unlike a count, **zero is a
  value** where the bounds allow it: a floor of `0.0` is the model-swap setting. Out-of-range values (`3.5` for
  `0.35`) and partly-numeric ones (`0.35 cosine`) are refused, not clamped or
  truncated.
* **`Env.list_of/3`** reads a comma-separated list of known names —
  `SEARCH_SEMANTIC_FLOOR_LEGS`. One unknown name refuses the whole value rather
  than being dropped, as does a list missing a required name, so a typo can
  never leave the floor judging less than the operator wrote.

### Cron variables

Every `KILN_*_CRON` variable takes an Oban cron expression or `@`-macro, used
exactly as written apart from surrounding whitespace. One of the off-spellings
(`false`, `0`, `no`, `off`) or a blank value turns that schedule off; like a
flag, the off-spellings are trimmed and matched in any case, so `FALSE`, `Off`
and `" no "` all work (#2790). The on-spellings (`true`, `on`, `yes`, `1`) are
not a schedule: like any value Oban cannot parse, they warn on stderr at boot
and leave the job unscheduled — a misconfigured schedule costs the schedule,
never the boot. `KILN_DEMO_RESET_CRON` is the one exception to blank meaning
off: blank keeps its default.

## Compile-time application config (not environment variables)

Every variable above is read from the process environment when its config
file is evaluated — almost all of them by `config/runtime.exs`, at boot. The
two keys below are not environment variables at all. They are
`Application.compile_env/3` reads, the same mechanism `:secure_session_cookie`
uses, because `KilnCMSWeb.Endpoint`'s `@session_options` is a module attribute:
it is fixed when the endpoint *compiles*, not when it starts (see
[`KilnCMSWeb.SessionCookie`](../lib/kiln_cms_web/session_cookie.ex)). Exporting
a shell variable at boot changes nothing.

A downstream deployment sets them in its overlay's `config/project.exs`, which
`config/config.exs` imports last so an overlay can override the core's config:

```elixir
config :kiln_cms,
  session_signing_salt: "…",
  session_encryption_salt: "…"
```

| Config key | Default | Purpose |
|------------|---------|---------|
| `:session_signing_salt` | `"Dsoh9oKb"` | Combined with `secret_key_base` (PBKDF2, via `Plug.Crypto.KeyGenerator`) to derive the session cookie's signing key. Not a secret by itself — `secret_key_base` carries the real entropy — but every deployment built from this open-source tree derives its keys from the same public value unless it overrides this. **Changing it signs every user out.** |
| `:session_encryption_salt` | `"8fso5iqxDfI"` | The same derivation, for the cookie's encryption key. The same sign-out warning applies. |

Both must be a non-empty string, and anything else **fails the build**. For the
encryption salt that is not pedantry: `Plug.Session.COOKIE` reads a `nil`
`:encryption_salt` as "sign, don't encrypt", with no error or warning, so the
session's contents would become readable by anyone holding the cookie. The
likeliest way to get a `nil` is to wire the key to `System.get_env/1` in
`config/project.exs`: a release is compiled in its own build stage, where that
variable is usually not set, so a hardcoded value is the safer choice here.

A third public salt of the same family, `live_view: [signing_salt: …]` on the
endpoint in `config/config.exs`, is **not** compile-time. It is endpoint config
read when the endpoint starts, so `config/project.exs` could always override it
with no code change. It signs LiveView session tokens, not the session cookie.
