# One-click deploy platforms

Kiln publishes a container image on every release
(`ghcr.io/the-verscienta/kiln_cms:<version>`), so a hosting platform can run it
without building anything. This page covers four platforms that can do that,
and the templates in the repository for each:

| Platform | File | How to start | Postgres + pgvector | Media storage |
|----------|------|--------------|---------------------|---------------|
| [Render](#render) | [`render.yaml`](https://github.com/The-Verscienta/kiln_cms/blob/main/render.yaml) | Deploy button | Render Postgres 17, works as-is | 1 GB disk |
| [Railway](#railway) | none (Railway keeps templates in its dashboard) | Recipe below | pgvector template (Postgres 18) | Volume |
| [Fly](#fly) | [`fly.toml`](https://github.com/The-Verscienta/kiln_cms/blob/main/fly.toml) | `fly launch` | Managed Postgres 17, enable `vector` once | Volume |
| [DigitalOcean](#digitalocean) | [`.do/app.yaml`](https://github.com/The-Verscienta/kiln_cms/blob/main/.do/app.yaml) | `doctl apps create` | Managed cluster 17, enable `vector` once | Spaces (S3) |

[![Deploy to Render](https://render.com/images/deploy-to-render-button.svg)](https://render.com/deploy?repo=https://github.com/The-Verscienta/kiln_cms)

For a server you run yourself (a VPS, Coolify, Kubernetes), use
[deploy.md](deploy.md) instead. Everything there still applies here; this page
covers only what is different on a platform.

> **Status.** The templates follow each platform's documentation as of
> September 2026. Before this page calls a platform verified, someone has to
> deploy it end to end: fresh deploy, `/setup`, publish a page, view it,
> restart, and check the page and its images are still there. Until then,
> treat the steps below as a well-researched first attempt, and report what
> differs on [#1529](https://github.com/The-Verscienta/kiln_cms/issues/1529).

## What every template does

- **Runs a pinned image tag**, never `latest`. Upgrading means changing that
  tag on purpose (see [Upgrading](#upgrading)).
- **Sets `SECRET_KEY_BASE` and `TOKEN_SIGNING_SECRET`.** Where the platform can
  generate a long enough value it does; otherwise you paste one from
  `openssl rand -base64 64 | tr -d '\n'`. Phoenix needs at least 64 bytes for
  `SECRET_KEY_BASE`.
- **Leaves `PHX_HOST` to the platform.** When `PHX_HOST` is unset, Kiln uses
  the platform's own hostname: `RENDER_EXTERNAL_HOSTNAME`,
  `RAILWAY_PUBLIC_DOMAIN`, or `<FLY_APP_NAME>.fly.dev`. The DigitalOcean spec
  binds `PHX_HOST` to `${APP_DOMAIN}`. When you add a custom domain, set
  `PHX_HOST` to it. It always wins.
- **Keeps media outside the image.** A platform's container filesystem is
  wiped on every restart, so the templates either mount a volume at
  `/app/media` with `KILN_MEDIA_ROOT=/app/media`, or use object storage. See
  [Media storage](#media-storage).
- **Health-checks `/up`**, which answers 200 once the database is reachable.
  `/up` and `/live` answer over plain HTTP, because the platform probes the
  container directly; every other path still redirects to HTTPS.
- **Creates the first admin at `/setup`.** Open
  `https://<your-host>/setup` once the deploy is live. The wizard only exists
  while there is no admin.

## Render

Click the button above, or create a Blueprint from the repository in Render's
dashboard. It creates:

- a web service running the image, on the `0.5c-512mb` plan (512 MB);
- a Postgres 17 database on the `0.1c-256mb` plan, reachable only from
  Render's private network;
- a 1 GB disk at `/app/media` for uploaded media.

You are asked for one value, **`SECRET_KEY_BASE`**. Render's generated values
are 44 characters, too short for Phoenix, so paste one from
`openssl rand -base64 64 | tr -d '\n'`. `TOKEN_SIGNING_SECRET` is generated.

Things to know:

- **No free tier for this Blueprint.** Disks need a paid web plan, and free
  Render Postgres is deleted after 30 days.
- **A disk limits the service to one instance** and turns off zero-downtime
  deploys: each deploy stops the old instance before starting the new one.
  For more than one instance, move media to object storage (`S3_BUCKET`) and
  remove the disk.
- **Image-backed services never redeploy on their own.** Upgrades are a tag
  change; see [Upgrading](#upgrading).

## Railway

Railway keeps templates in its dashboard rather than in a repository file, so
this is the recipe for building one. Once someone publishes it, a
Deploy on Railway button for it can go in the README.

1. **Database.** Add Railway's pgvector template. It runs Postgres 18 and
   creates the `vector` extension for you. Kiln's CI tests Postgres 16 and
   the compose files run 17, so Postgres 18 is not yet verified; the image's
   `pg_dump` 18 can back it up ([Backups](#backups)). The plain Railway Postgres template has
   no pgvector and will fail the first migration.
2. **App service.** Add a service from the Docker image
   `ghcr.io/the-verscienta/kiln_cms:1.19.1` with these variables:

   | Variable | Value |
   |----------|-------|
   | `DATABASE_URL` | `${{Postgres.DATABASE_URL}}` (use your database service's name) |
   | `SECRET_KEY_BASE` | `${{secret(64, "abcdef0123456789")}}` |
   | `TOKEN_SIGNING_SECRET` | `${{secret(64, "abcdef0123456789")}}` |
   | `KILN_MEDIA_ROOT` | `/app/media` |
   | `CLIENT_IP_HEADER` | `x-real-ip` (per-visitor rate limits; see [below](#client-addresses-and-rate-limiting)) |

   Railway sets `PORT`, and Kiln listens on it.
3. **Volume.** Attach a volume to the app service, mounted at `/app/media`.
4. **Networking.** Generate a public domain. Kiln reads it from
   `RAILWAY_PUBLIC_DOMAIN`.
5. **Health check.** Set the path to `/up`. Railway only checks during a
   deploy, and sends `Host: healthcheck.railway.app`. Kiln answers that probe
   normally, including with `TENANT_STRICT_HOST` on, because health probes
   are exempt from host checks.

A volume limits the service to one replica and causes a short outage on each
redeploy. Railway's free plan caps a volume at 0.5 GB.

## Fly

Fly has no deploy button. With [`flyctl`](https://fly.io/docs/flyctl/install/)
installed:

```bash
fly launch --from https://github.com/The-Verscienta/kiln_cms --copy-config --no-deploy
```

`fly launch` asks for an app name and region and writes them into your copy of
`fly.toml`. Then create the database:

```bash
fly mpg create --pg-major-version 17
```

Open the cluster's **Extensions** page in the Fly dashboard and enable
`vector`, then attach it, which sets `DATABASE_URL`:

```bash
fly mpg attach <cluster-id>
```

Set the secrets:

```bash
fly secrets set SECRET_KEY_BASE="$(openssl rand -base64 64 | tr -d '\n')" TOKEN_SIGNING_SECRET="$(openssl rand -base64 64 | tr -d '\n')"
```

Deploy. The first deploy creates the `kiln_media` volume from `fly.toml`:

```bash
fly deploy
```

Things to know:

- **Managed Postgres is the main cost.** Its smallest plan is about $38 a
  month, with no free tier. The app machine (1 GB) is a few dollars a month.
- **`DATABASE_URL` goes through PgBouncer.** It runs in session mode by
  default, which Kiln needs: migrations take an advisory lock, and the job
  queue uses `LISTEN`. Don't switch the pooler to transaction mode.
- **The machine stays running** (`auto_stop_machines = "off"`). Scheduled
  publishing, webhooks and email run in the background job queue, and a
  stopped machine does not run it.
- **A volume belongs to one machine.** Keep the app at one machine, or move
  media to object storage (`fly storage create`, then the `S3_*` variables in
  [environment-variables.md](environment-variables.md)) before scaling out.

## DigitalOcean

App Platform's Deploy button builds from a git branch and offers only a dev
database. Neither fits: building from `main` ships unreleased code, and a dev
database's user can't create the `vector` extension, since pgvector is not a
trusted extension. So the spec is deployed with
[`doctl`](https://docs.digitalocean.com/reference/doctl/) instead:

1. **Database.** Create a managed Postgres 17 cluster named `kiln-db` with a
   database named `kiln`. Connect as `doadmin` and run
   `CREATE EXTENSION vector;` in that database once.
2. **Media.** App Platform has no persistent disk, so media goes to Spaces.
   Create a bucket and an access key.
3. **Secrets.** Copy [`.do/app.yaml`](https://github.com/The-Verscienta/kiln_cms/blob/main/.do/app.yaml)
   and replace every `CHANGE_ME`: the two secrets
   (`openssl rand -base64 64 | tr -d '\n'`), the bucket name, its public URL,
   and the key pair. Change `S3_ENDPOINT_HOST` and `region` if you are not in
   New York.
4. **Deploy:**

   ```bash
   doctl apps create --spec .do/app.yaml
   ```

The spec sets `S3_ACL=public_read`, because Spaces objects are private unless
uploaded public. The smallest App Platform size (512 MB) may be enough for a
small site; the spec uses 1 GB.

## Media storage

Without configuration, the Local storage adapter writes under the release's
own `priv/uploads`, which in the image is
`/app/lib/kiln_cms-<version>/priv/uploads`. That path changes with every
version, and a platform wipes it on every restart. There are two ways to keep
media:

- **A volume at `KILN_MEDIA_ROOT`.** Setting `KILN_MEDIA_ROOT=/app/media`
  moves Local storage there: public files to `/app/media/public` (served at
  `/uploads`), private ones to `/app/media/private` (never served). Mount the
  platform's volume at `/app/media`. The in-app backup archives that directory
  too, so you don't need to set `MEDIA_DIR` separately. Kiln marks the volume, and
  refuses uploads while it isn't mounted
  ([Volume markers](media-pipeline.md#volume-markers)).
- **Object storage.** Set `S3_BUCKET` and the rest of the `S3_*` variables
  (see [environment-variables.md](environment-variables.md)).
  `KILN_MEDIA_ROOT` is ignored then. This is the choice for more than one
  instance, and the only one on DigitalOcean.

**Volume ownership.** The image runs as `nobody` (uid 65534). The image's own
`/app/media` belongs to `nobody`, but a platform volume mounted over it may
belong to `root`, and then every upload fails. Kiln checks this at boot, and
if it can't write there it logs *"Media storage directory … is not
writable"*. If you see that, either make the volume writable by uid 65534 or
switch to object storage. Whether each platform's volumes need this is one of
the things the verification drill will confirm.

## Client addresses and rate limiting

Kiln's per-IP rate limits (sign-in brute-force protection included) need the
real client address. Behind a proxy on your own server, Kiln takes it from
`X-Forwarded-For` (or the header `TRUSTED_PROXY_HEADER` names), but only when
the proxy's address is listed in `TRUSTED_PROXIES`; see
[Behind your own proxy](#behind-your-own-proxy). None of these four platforms documents the address range
its proxy connects from, so the templates leave `TRUSTED_PROXIES` unset:
guessing a range risks trusting addresses that aren't the proxy. DigitalOcean
also puts its own ingress address in `X-Forwarded-For`, so even a correct
`TRUSTED_PROXIES` wouldn't help there.

Three of the platforms instead write the client's address into a header of
their own, and `CLIENT_IP_HEADER` tells Kiln to read it (#1548):

| Platform | `CLIENT_IP_HEADER` | Honoured only while these are set | Template |
|----------|--------------------|-----------------------------------|----------|
| Fly | `fly-client-ip` | `FLY_APP_NAME` and `FLY_MACHINE_ID` (Fly sets both in every Machine) | set in `fly.toml` |
| Railway | `x-real-ip` | `RAILWAY_SERVICE_ID` and `RAILWAY_ENVIRONMENT_ID` (Railway sets both) | in the recipe above |
| DigitalOcean | `do-connecting-ip` | `APP_ID`, holding an app id (the spec binds it to `${APP_ID}`) | set in `.do/app.yaml` |
| Render | not available | | |

**Why the second column.** A header is something any client can send. Trusting
one is safe only when every request reaches the app through the platform's
proxy, which sets or overwrites it. So Kiln honours `CLIENT_IP_HEADER` only when
the platform's own variables are present too. Copied into a deployment
anywhere else, it is ignored, and Kiln logs one error saying why. Unless
`TRUSTED_PROXIES` lists proxies, the admin allowlist and API keys bound to networks
then refuse every request with a forwarding header, because the setting says
there is a proxy and Kiln can't tell who is behind it. On
DigitalOcean the check is weaker: App Platform injects no variable of its own,
so the marker is the `${APP_ID}` binding, which only App Platform resolves.
Don't set `APP_ID` by hand.

How the header is used:

- **It wins over `TRUSTED_PROXIES`** when both are set; the list isn't read.
- **A request without the header**, or with anything other than one address
  in it, has no known visitor. Rate limits count the address that connected,
  and the [admin allowlist](admin-allowlist.md) and API keys bound to networks
  refuse the request, even when that address is on their list. That covers
  health probes, and a request from another app on the platform's private
  network, which doesn't pass through the proxy. That private path is the one residual risk: Kiln
  can't tell a header the proxy wrote from one a neighbouring app wrote
  itself, so another app on the same private network (on Fly, any app in your
  organization) could pick its own rate-limit bucket. The public internet
  can't, because it only reaches Kiln through the proxy.
- **Live connections see the client too.** A WebSocket handshake hands the
  app only `X-…` headers (a Phoenix limit), so Kiln copies the honoured
  header into its own `x-kiln-client-ip` before anything else runs, and
  removes any `x-kiln-client-ip` a request arrives with (#2494,
  [ADR 0115](decisions/0115-the-endpoint-copies-a-trusted-platform-client-address-header-into-an-app-owned-x-header-that-sockets-read-and-clients-can-never-set.md)).
  So on Fly, Railway and DigitalOcean the sign-in form (which submits over
  the live connection), the admin allowlist, the IP block list and the
  `/ws/collab` and `/ws/bridge` sockets all see the visitor's address. The
  private-network caveat above applies to them too. A live connection whose
  request carried no platform header (or with `CLIENT_IP_HEADER` unset or
  refused) keys its limits on the platform proxy's address, as before.
- **With the admin allowlist on, list both address families.** Since #2494 a
  console page's live connection is judged on your own address as well as
  the page load's. On a dual-stack network the page may load over IPv4 and
  connect over IPv6, so list both your IPv4 and your IPv6 ranges, or a
  console page loads and then turns into a page titled "The console can't
  connect from this network" as its live connection is refused.
  See "On Fly.io and DigitalOcean App Platform" in
  [Restricting sign-in to your networks](admin-allowlist.md).

- **An API key bound to its own networks is judged on this address too.**
  Where Kiln sees only the proxy's address (Render, or Fly, Railway and
  DigitalOcean with `CLIENT_IP_HEADER` unset), such a key is
  refused from everywhere, with the answer an invalid key gets, unless its
  networks include the proxy's own address: then it is accepted from anywhere.
  With `CLIENT_IP_HEADER` set but refused, and no `TRUSTED_PROXIES` that
  resolves the visitor, a request with a forwarding header is refused whatever
  the key's networks; one without is judged on the address that connected.
  Get the client address right before you bind a key. The form that creates
  the key warns when the admin's own connection arrives with a forwarding
  header, but not from a proxy `TRUSTED_PROXIES` lists, and
  `CLIENT_IP_HEADER` isn't honoured. On Render, leave a key's networks empty.

**Render** documents neither a proxy range nor a header of its own, so a
Render deployment keeps one shared bucket per deployment, and Kiln logs a
warning about it on the first proxied request. Render sits behind Cloudflare,
which sends `True-Client-IP`, but Render doesn't document or promise that
header, so Kiln doesn't offer it.

The same address decides **search-engine verification** (#2254). Kiln checks
a request that claims to be Googlebot or another search engine against DNS for
the client's address; where that address is the proxy's (Render, or any
platform without `CLIENT_IP_HEADER` or `TRUSTED_PROXIES`), no claim can be
verified, so search engines are held to the browser rate instead of the
`KILN_BOT_BUDGET_SEARCH_ENGINE_PERCENT` default of 200%. Nothing errors. See
[Verified search engines](bot-budgets.md#verified-search-engines).

### Behind your own proxy

This is for a proxy you run or rent yourself: nginx, Caddy, Traefik, Coolify, a
cloud load balancer. The rule is in
[ADR 0123](decisions/0123-only-a-listed-address-is-a-proxy-one-header-names-the-client-and-an-unnamed-client-passes-no-address-check.md).

1. **List every hop in `TRUSTED_PROXIES`.** Only a listed address counts as a
   proxy. Private addresses must be listed too: the Docker network, the load
   balancer's subnet, `127.0.0.1` for a proxy on the same host as a Kiln that
   doesn't run in a container.

   ```sh
   # A load balancer in front of a proxy that reaches Kiln over a Docker network:
   TRUSTED_PROXIES=192.0.2.10,172.18.0.0/16
   ```

   List the proxies' own addresses, not a wide range such as `10.0.0.0/8`:

   - Anything on a listed address can say who the visitor is.
   - **A visitor whose own address is inside a listed range is taken for a
     proxy.** Kiln then finds no visitor in the header, and the admin allowlist
     and API keys bound to networks refuse them. That typically hits staff on an
     office or VPN network.
2. **Find out which header your proxy writes itself.** Caddy, Traefik, HAProxy
   with `option forwardfor` and the cloud load balancers write
   `X-Forwarded-For`, which is what Kiln reads by default. nginx writes nothing
   until you tell it to:

   ```nginx
   proxy_set_header X-Forwarded-For $proxy_add_x_forwarded_for;
   ```

   If your proxy writes only `X-Real-IP`, `X-Client-IP` or `Forwarded`, set
   `TRUSTED_PROXY_HEADER` to that name. **Don't skip this step**: such a proxy
   passes the visitor's own `X-Forwarded-For` through, and Kiln would believe
   it.
3. **Restart, then check it** as below.

### No proxy at all

If visitors connect to Kiln directly, on a server of your own with nothing in
front, set `TRUSTED_PROXIES=none`. Kiln then ignores forwarding headers without
wondering whether a proxy sent them, and
[smart 404 blocking](ip-blocking.md#with-no-proxy-in-front) counts requests that
carry one.

- **Never on the four platforms above.** Each puts its own proxy in front.
- **Never behind a CDN or load balancer**, one with a public address included. Each
  is a proxy, and under `none` all its visitors count as one: they share one
  rate-limit bucket, an allowlist or key network that holds its address admits
  them all, and smart 404 blocking can block it.
- **On its own.** `none` beside an address contradicts itself, so nothing is
  trusted and Kiln logs one error.
- **Not with `CLIENT_IP_HEADER`.** Where that is honoured, it decides and `none`
  has no effect. Where it is refused, one setting says there is a proxy and the
  other that there is none, so the admin allowlist and API keys bound to networks
  refuse every request with a forwarding header. Remove `CLIENT_IP_HEADER`.

### Checking what Kiln sees

From a machine outside your network, whose public address you know, send a
sign-in that fails, with a made-up address in every header:

```sh
curl -s -o /dev/null -w '%{http_code}\n' https://cms.example.com/api/auth/sign_in \
  -H 'Content-Type: application/json' \
  -H 'X-Forwarded-For: 192.0.2.99' -H 'X-Real-IP: 192.0.2.99' \
  -H 'X-Client-IP: 192.0.2.99' -H 'Forwarded: for=192.0.2.99' \
  -d '{"email": "nobody@example.com", "password": "not-a-password"}'
```

Then open the site's [security log](security-events.md) and find the **Failed
sign-in**. Its address must be the machine's own.

| It shows | What to do |
|---|---|
| The machine's address | Nothing. The setup is right. |
| Your proxy's address, or a private one | Add that address to `TRUSTED_PROXIES`, or name the header your proxy writes in `TRUSTED_PROXY_HEADER`. |
| `192.0.2.99` | The proxy passes the visitor's own header through. Name the header the proxy writes itself in `TRUSTED_PROXY_HEADER`, or make it overwrite or append to `X-Forwarded-For`. |

The application log helps as well. Each of these is logged once per node, and
none names an address:

| The log says | Meaning |
|---|---|
| "TRUSTED_PROXIES is unset" | A proxy is in front and Kiln doesn't know it, or a visitor sent the header. List the proxy, or set `none` if [there is none](#no-proxy-at-all). |
| "TRUSTED_PROXIES is none", and a forwarding header "arrived from a loopback or private address" | There almost certainly is a proxy. List every hop instead of `none`. |
| "arrived from a private address that TRUSTED_PROXIES does not list" (or "public", "loopback"; once for each) | A hop is missing from the list, or something reaches Kiln without the proxy. |
| "sent a forwarding header, but not x-forwarded-for" | The proxy writes another header. Set `TRUSTED_PROXY_HEADER`. |
| "sent x-forwarded-for, but it names no visitor" | Every address in the header is on the list, or it can't be read. Usually a range in `TRUSTED_PROXIES` covers the visitors' own addresses. List only the proxies. |
| "named one client in x-forwarded-for and another in x-real-ip" | One of the two is not the proxy's. Check which one it writes. If it writes the first and passes the second through, a visitor who sent the second causes this line, and nothing needs changing. |
| "TRUSTED_PROXY_HEADER=... is not a header Kiln can read" | A spelling Kiln doesn't know. No header is believed until you fix it. |
| "TRUSTED_PROXIES could not be parsed" | One entry isn't an address or a range, or `none` stands beside another entry. Nothing is trusted until you fix it. |

One mistake is not logged: a listed proxy that sends no forwarding header at all.
A load balancer's health checks look the same, so Kiln can't tell them apart. The
sign-in check above shows it: the address is your proxy's.

While Kiln can't tell who a visitor is, the public site works as usual, rate
limits count the proxy as one client, and the admin allowlist and API keys bound
to networks refuse the request.

## Upgrading

Each template pins an image tag. To upgrade:

1. Read the new release's `### Upgrade notes` and `### Breaking` sections in
   [CHANGELOG.md](https://github.com/The-Verscienta/kiln_cms/blob/main/CHANGELOG.md).
2. Change the tag: `image.url` in `render.yaml` (then sync the Blueprint),
   the image in Railway's service settings, `[build] image` in `fly.toml`
   (then `fly deploy`), or `tag` in `.do/app.yaml` (then
   `doctl apps update <app-id> --spec .do/app.yaml`).

Migrations run on boot, as on any deployment, after a database backup that
these templates keep on the container's own disk ([below](#backups)).

### Which tag to pin

| Tag | Moves | Use it when |
|-----|-------|-------------|
| `1.0.0`, `1.0.3` (exact) | Never | **Recommended.** Every upgrade is a change you made and can roll back. |
| `1` (floating major, from 1.0.0) | To each new final `1.x` release: patches and minors | You want fixes without editing the tag, and accept a minor release, with its migrations, landing on the next restart or redeploy |
| `latest` | To the highest final release, across majors | Trying Kiln out. Never for a site you keep |

`1` and `latest` never point at a release candidate. They also never move
backwards: a security patch for the previous minor (see
[SECURITY.md](https://github.com/The-Verscienta/kiln_cms/blob/main/.github/SECURITY.md#supported-versions))
is published under its exact tag only. If you stay on the previous minor
during its 90-day window, pin exact versions and move to each patch yourself.
There is no floating minor tag (`1.0`): the previous minor stops getting fixes
after those 90 days, so a tag that floated on it would go quiet.

Whether a floating tag is re-pulled depends on the platform. Most keep the
image they first pulled until you redeploy, so a floating tag saves you the
edit, not the redeploy.

## Backups

**The backup each boot takes before migrating needs a volume.** When a
migration is pending, the boot dumps the database into `BACKUP_DIR`
(default `/var/backups/kiln`) before it migrates
([deploy.md](deploy.md#the-backup-before-migrations)). None of these templates
mounts a volume there: Fly and Render mount theirs at `/app/media`, Railway's
recipe does the same, and DigitalOcean has none. So the dump is written to
the container's own disk, the boot log says "WARNING: BACKUP_DIR is on the
same file system as /…", and the backup is lost at the next restart or
deploy. Either mount a volume at `BACKUP_DIR`, or set
`BACKUP_BEFORE_MIGRATE=false` and rely on the platform's database backups.
On Fly and Render the one volume a machine or service can have is the media
one, so a volume for `BACKUP_DIR` means moving media to object storage first
([Media storage](#media-storage)). Don't point `BACKUP_DIR` inside
`/app/media`: the media backup would archive the backups. The dump also adds
its own time to the boot, before the health check can pass.

**Railway's pgvector template runs Postgres 18**, which the image's
`pg_dump` 18 dumps (#3530); before that image, its `pg_dump` 17 refused it, so
an image older than #3530 on Railway stops the boot before migrating. Set
`BACKUP_BEFORE_MIGRATE=false` there if you pin such an image.

The platform's database backups cover the database. What they don't cover:

- **`SECRET_KEY_BASE`.** Encrypted columns (DKIM keys and other secrets) can't
  be read without the same value, so keep it wherever you keep the database
  backups. See [backups.md](backups.md#what-must-be-backed-up).
- **The backup encryption key**, if you
  [encrypt Kiln's own backups](backups.md#encrypting-backups). On a platform
  with no secret files, set `BACKUP_ENCRYPTION_RECIPIENT` alone: it is a
  public key, and the private one never reaches the platform.
- **Media on a volume.** The in-app backup (**Backups** in the console,
  platform admins only) archives
  `KILN_MEDIA_ROOT`, but it writes the archive to `BACKUP_DIR` on the
  container's own disk, which the platform wipes. Snapshot the volume with the
  platform's tools, or set `BACKUP_RCLONE_REMOTE`: the official image ships
  `rclone`, so each in-app backup is then copied off-site, and a copy that
  fails fails the backup. Configure the remote with `RCLONE_CONFIG_<NAME>_*`
  variables (the platform's secrets) rather than a connection-string
  remote, which would hold the credentials in a plain variable. An image of your
  own that leaves `rclone` out fails every in-app backup while the variable
  is set. See
  [backups.md](backups.md#it-needs-the-client-tools-in-the-image).
  Instead of, or as well as, that remote, a platform admin can add an
  **S3-compatible storage** destination on the **Destinations** tab of
  **Backups**: its key pair is stored in the database, encrypted with a key
  derived from `SECRET_KEY_BASE`, so it needs no platform secret
  ([Send backups to several destinations](backups.md#send-backups-to-several-destinations)).
  Keep the bucket's details and keys outside Kiln as well, since the
  database that lists them is one of the files the bucket holds
  ([Keep destination credentials outside Kiln](backups.md#keep-destination-credentials-outside-kiln)).
  An **SFTP server** destination works the same way, for a storage box or
  a server you reach over SSH
  ([Back up to an SFTP server](backups.md#back-up-to-an-sftp-server)), and
  so does a **WebDAV server** destination, for a Nextcloud or a NAS
  ([Back up to a WebDAV server](backups.md#back-up-to-a-webdav-server)).

**Retention on a destination, with a `BACKUP_DIR` the platform wipes.** A
destination's retention deletes only the backups this backup directory's
in-app backups sent, by the id the app keeps in `BACKUP_DIR/.kiln-dir-id`.
On the container's own disk, each deploy starts a new id, and the backups
earlier containers sent are kept from then on, so the destination grows.
Mount `BACKUP_DIR` on a volume, or, after a deploy, adopt the earlier ids on
the **Destinations** tab
([Adopt another backup directory](backups.md#adopt-another-backup-directory)),
or prune the old backups with the store's own tools, such as a bucket
lifecycle rule.
