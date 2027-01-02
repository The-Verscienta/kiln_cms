# KilnCMS

KilnCMS is a self-hosted CMS for **content that has to be right: everywhere in
seconds, provably.** When you publish or withdraw a document, Kiln notifies
connected consumers. It records editorial decisions, signs published
artifacts and tracks delivery acknowledgements. [Right, everywhere,
provably](docs/right-everywhere-provably.md) explains what that evidence
covers and where downstream verification is still needed.

It is headless and traditional at once: the same app serves your website and
the JSON:API and GraphQL APIs. It runs as one container plus PostgreSQL, and
is built on **Phoenix · Ash · LiveView · Tailwind · Elixir**, with the **Ash
Framework** at its core. Client interactivity is handled by LiveView +
colocated JS hooks — no Surface, no Alpine.js.

Start with the [roadmap](ROADMAP.md) for priorities and the
[planning index](docs/planning-index.md) for architecture, release decisions
and earlier plans.

## Run it

From a checkout, with Elixir 1.20+ / OTP 29+, Node.js 22 and Docker:

```bash
docker compose up -d postgres   # the only required service
mix setup                       # deps, database, assets, and a seeded admin
mix phx.server
```

Then open <http://localhost:4000/editor> and sign in as `admin@kiln.test` /
`kilnadmin123` (dev only; [Creating an admin user](#creating-an-admin-user)
says how to change them). [Getting started](docs/getting-started.md) is the
fuller tour, and the [section below](#getting-started) has the optional
services. To run the published image instead of a checkout, see
[`docs/deploy.md`](docs/deploy.md) or a
[one-click platform](docs/deploy-platforms.md).

## Status & maturity

**Content that has to be right, shipped in steps.** The wedge ships in
minors: webhooks that name the other pages a change touched (1.3), retractions that cannot be silently lost (1.4), every publish and
withdrawal timed to endpoint acknowledgement (1.5; first number p95 0.58 s, unpublish to last
endpoint, on [benchmarks](docs/benchmarks.md#live-delivery-unpublish-to-last-endpoint)),
a "what readers saw" trail per document (1.6), every published page
signed by default (1.7), a public change feed over Server-Sent Events,
`GET /api/feed`, that resumes from a `/api/sync` cursor (1.9;
[live updates](docs/headless-consumer-guide.md#live-updates-follow-the-change-feed)),
and checks that a consumer's page really shows a change (1.18;
[page checks](docs/webhooks.md#check-that-the-page-really-changed)).
The Phoenix Channels transport and the client subscribe helpers are not
shipped yet; the
[guide](docs/right-everywhere-provably.md#what-is-not-built-yet) lists what
is still to come.

**Stable (`v1.20.0`), single maintainer, and consumed as a source overlay
rather than a package.** If you are evaluating KilnCMS for a team, read this
section before the feature list.

**How it is consumed.** KilnCMS is **not published on Hex**. A downstream site
pins this repository as a **git submodule**, adds its own content types under
[`projects/<name>/`][overlay], and moves the pin between tagged releases with
`mix kiln.update` (see
[Releasing](docs/releasing.md#updating-a-project-to-a-release)). Your code
layers onto the core; you do not fork it and you do not `mix deps.get` it. The
interface that layering is written against — which surfaces are promised, and
what a minor release may still do to you — is the **overlay contract**
([`docs/overlay-contract.md`](docs/overlay-contract.md)).

[overlay]: https://github.com/The-Verscienta/kiln_cms/blob/main/projects/README.md

<!-- That one is an absolute URL for a different reason than the `.github/`
     links further down. `README.md` is the basename of four registered ExDoc
     extras (this one, `examples/`, `projects/`, `clients/elixir/kiln_client/`),
     and ExDoc resolves a relative `README.md` link to the last of them
     whatever path is written — so `[...](projects/README.md)` silently lands
     on the Elixir client's page in `mix docs` output, with no warning to say
     so. The relative README links already in the guides have the same problem;
     not fixed here. -->

A prebuilt container image is published to GHCR on every release tag, if you
want to run the core without a checkout:

```bash
docker pull ghcr.io/the-verscienta/kiln_cms:latest   # linux/amd64
```

`latest` is for trying it out. For a site you keep, pin the exact version
(`:1.20.0`), or the floating major (`:1`) if you want patches and
minor releases without editing the tag;
[which tag to pin](docs/deploy-platforms.md#which-tag-to-pin) has the
trade-offs.

That image is the **project-agnostic core**. An overlay builds its own from the
same [`Dockerfile`](https://github.com/The-Verscienta/kiln_cms/blob/main/Dockerfile)
with `--build-arg PROJECT=<name>`.

**What 1.0 means for API stability.** From 1.0.0 the covered surfaces below
are a promise: removing one, or changing what it means, takes a major release
and goes through the deprecation path. Semver here is interpreted against the
overlay contract, not against every module: **major** = an overlay needs code
changes to compile, **minor** = new capability plus possible migrations,
**patch** = fixes (the full definition is at the top of
[`CHANGELOG.md`](CHANGELOG.md)). Every surface carries exactly one label; the
detail behind each is in
[`docs/overlay-contract.md`](docs/overlay-contract.md), which carries this same
table:

<!-- surface-labels:start -->
<!-- This table appears twice, in README.md and in docs/overlay-contract.md,
     and test/kiln_cms/docs/surface_labels_test.exs fails when the copies
     differ. Edit both. -->

| Label | What it means | Surfaces |
|---|---|---|
| **Covered** | A rename, a removal or a change of meaning needs a major release and goes through the deprecation path. Additions are not breaking | The overlay contract: the `KilnCMS.CMS.Content` options and the two `*_pattern` token vocabularies; the `__kiln_*__/0` functions; the workflow action names on a content resource; the merge-argument convention; `Kiln.Plugin` callbacks; `Kiln.Block` and its DSL, the `_type` and `_version` attributes, `Kiln.Block.Renderer` and `Kiln.Block.Info`; `Kiln.FieldType`; `Kiln.Advisory` and `Kiln.Forms.SpamCheck`; `Kiln.SafeFetch`; `Kiln.Plugins`, `Kiln.Version`, `Kiln.Updates` and `Kiln.Tokens`; `KilnCMS.Blocks`, `KilnCMS.Blocks.Upcaster` and `KilnCMS.CMS.ContentTypes`; `KilnCMS.Firing.refire/3` and `refire!/3`; `KilnCMS.Migrations`; `KilnCMS.SchemaExport` and `KilnCMS.Branding`; `KilnCMSWeb.PluginRouter` and `KilnCMSWeb.AshJsonApiRouter`; the config keys; the build conventions; the `public-*` CSS hook classes; the documented environment variables; `mix kiln.update` with its documented flags, `mix kiln.plugins.doctor` and `mix kiln.search.check`. Over HTTP, under the [API guide](docs/api.md)'s own, stricter policy: `/api/json` and `/gql`, reads and documented writes; `/api/auth/sign_in` and `/api/auth/recovery`; `/api/keys/rotate`; `/api/security/posture`, `/api/security/plugin-health` and `/api/security/plugin-health/check` (each additive only, under its own `version`); `/api/content/:type/:slug`, `/api/content/:type/:slug/open-now` and `/api/content/:type/:id/revisions`; `/api/sync` and `/api/feed` (its event names, `data` fields and `busy` / `reset` reasons; ids are opaque); `/api/search` (the request and the response, not the order); `/api/resolve`; `/api/menus` and `/api/menus/:key`; `/api/ask`; `/api/locales`; `/api/site` (its three keys, each always present); `/api/schema`; `/api/provenance/verify/:type/:slug`, `/api/provenance/:type/:slug` and `/api/provenance/public-key` (provenance is on by default since 1.7); `/api/media`, `/api/media/import-url` and `/api/media/uploads[/complete]`; `/api/forms/:slug` and `embed.js`; `/mcp`; `bridge.js`; `/sitemap.xml`, `/news-sitemap.xml`, `/feed.xml` and `/feed.json`; `/preview/:token`; image transform URLs, `/media/:id/t/:ops`; and webhook deliveries: event names, payloads, and the `x-kilncms-webhook-signature` scheme |
| **Covered, off by default** | Not a fourth label. These ship switched off and are **supported when enabled**: bugs in them are fixed like any other, and "off" is a default, not a stability rating. Each one's switch is a covered environment variable or config key, its console screens are internal like every other admin path, and its HTTP surface, where it has one, is covered | AI block assist; the SEO generator; content experiments; oEmbed cards; demo mode; the compliance gates; referrer analytics; SSO (OIDC) and two-factor authentication, both compile-gated; the per-site integrations for AI, search, storage, push, SSO and mail |
| **Internal** | May change in any release, including a patch, without a deprecation | Everything under `KilnCMSWeb.*` except the two routers above: LiveViews, components, the component kit's class names, and the `/editor/...` admin paths, including the per-site integration screens; AshAdmin at `/admin`; `KilnCMS.*` internals not named above (changes, calculations, workers, and anything `@doc false`); the internal write actions a content resource carries for its own bookkeeping; the console's `side-*` classes and admin design tokens; core Oban queue names; search ranking behaviour and its tuning defaults; the generated GraphQL schema module itself, as distinct from the schema it produces; seeds, fixtures, `projects/example/` and `test/support/`; `to_markdown/1` on a block module; a hand-rolled `@behaviour` when a callback is added; every other `mix kiln.*` task, and the code `mix kiln.gen.content` and `mix kiln.gen.plugin` write; `Kiln.Release.UpgradePolicy` and the modules under it, as Elixir functions (what its command reads and writes is Experimental, below) |
| **Experimental** | Incomplete, or resting on a dependency that is not stable yet. May change or be withdrawn in a minor | Semantic and hybrid search and the Meilisearch backend (both feature-flagged off, and the models need a `KILN_ML=1` build); `/api/content/:type/:slug/related`, which is empty without semantic search; the Bumblebee cross-encoder reranker (`rerank: false`; its model path is not exercised in CI); the CRDT collaborative-editing prototype (`:collab_prototype`, dev and test only); GraphQL subscriptions over `/ws/gql` (on, but built on `ash_graphql`'s subscription DSL, which is still beta); the updater's endpoints, `/api/updater/request`, `/api/updater/request/claim` and `/api/updater/reports` (built additive only under a version of their own, but no shipped updater calls them yet); the `bin/upgrade-policy` command's input, output, exit codes and reasons (*The policy command* in `docs/releasing.md`), for the same reason, and built to be frozen once one does |
<!-- surface-labels:end -->

There are two exceptions. The first is written down in [ADR 0084](docs/decisions/0084-a-minor-release-may-tighten-a-documented-write-when-the-old-input-corrupted-data-or-bypassed-review.md): a minor release may refuse
input a documented write used to accept when accepting it broke reads, corrupted content or let a change
skip review. It is listed under Breaking, with the request before and after.

The second is a single security exception ([ADR 0124](docs/decisions/0124-the-manifest-endpoint-answers-not-found-for-content-with-no-stored-manifest-and-that-ships-without-a-major-release.md)):
the provenance endpoints no longer sign a manifest on request, so content with no stored manifest
answers `404`. Any other needs a decision of its own.

**Bus factor is one.** KilnCMS has a single maintainer
([@The-Verscienta](https://github.com/The-Verscienta)), and 1.0 did not wait
for a second one. There is one merged external contribution
([#1445](https://github.com/The-Verscienta/kiln_cms/pull/1445)), and a
large share of the commit history is AI-pair-programmed (every such commit is
`Co-Authored-By`-attributed).

The part of the system where a mistake costs most had an **outside review**
before 1.0 ([#1536](https://github.com/The-Verscienta/kiln_cms/issues/1536),
2026-09-29). It covered the authentication surface: sign-in with the
first-factor hold, TOTP, passkeys and remember-me; the session cookie;
password reset and confirmation; SSO (OIDC); API keys and bearer tokens; and
tenant resolution. Five of the six were found sound. The sixth had two P1
findings, both about password rotation: changing or resetting a password did
not revoke existing sessions and remember-me tokens, and a reset did not
disconnect open LiveViews. Both were fixed in
[#1764](https://github.com/The-Verscienta/kiln_cms/pull/1764) before the
first release candidate.

Beyond that, what offsets a bus factor of one is mechanical rather than
social: a `mix precommit` gate and a CI suite that includes dialyzer, sobelow,
`mix deps.audit` and `mix hex.audit`, a policy-coverage guard that fails the build for an Ash
resource with no authorizer, an overlay-drift job, and a release-image build.
The [issue tracker](https://github.com/The-Verscienta/kiln_cms/issues) is the
project's real backlog, including its own audit findings. If that bus factor is
a blocker for you, it should be — say so in an issue; the surfaces most worth a
second pair of eyes are named in
[`docs/threat-model.md`](docs/threat-model.md). Concerns about the project's
direction or maintenance go in an
[issue](https://github.com/The-Verscienta/kiln_cms/issues); a suspected
vulnerability goes through the private report described in
[`.github/SECURITY.md`](https://github.com/The-Verscienta/kiln_cms/blob/main/.github/SECURITY.md),
never an issue.

**Getting help, and reporting problems.** Questions and bugs belong in
[issues](https://github.com/The-Verscienta/kiln_cms/issues); see
[`.github/SUPPORT.md`](https://github.com/The-Verscienta/kiln_cms/blob/main/.github/SUPPORT.md)
for what goes where and what response time to actually expect. **Security
problems never go in an issue** — report them privately
([`.github/SECURITY.md`](https://github.com/The-Verscienta/kiln_cms/blob/main/.github/SECURITY.md)).

<!-- Those two are full URLs, not relative paths, for the reason spelled out
     under "Security" below: `.github/` is outside ExDoc's `extras`, so a
     relative link fails `mix docs --warnings-as-errors`. -->

## Stack

| Concern | Choice |
|---|---|
| Domain modeling | **Ash** (`ash`, `ash_postgres`, `ash_phoenix`) |
| Admin | **AshAdmin** at `/admin` (dev/CRUD tool, not the editor UI) |
| Headless APIs | **AshJsonApi** (`/api/json`) + **AshGraphql** (`/gql`) |
| Versioning | **AshPaperTrail** (full history on Page/Post) |
| Workflow | **AshStateMachine** (draft → in_review → published → archived) |
| Real-time | Native **`Phoenix.PubSub`** — no external broker (decision D1) |
| Database | PostgreSQL via AshPostgres |
| Optional infra | Dragonfly / Meilisearch / MinIO behind Compose profiles (D2) |

## Content model

Resources live in `lib/kiln_cms/cms/`:

- **`Page`** / **`Post`** — strongly-modeled content carrying an **embedded block tree**
  (`blocks` is an array of typed blocks, `KilnCMS.CMS.BlockUnion` — decision **D3**, not a
  separate table). Both have paper-trail history and the publishing state machine, from
  `use KilnCMS.CMS.Content`, which an overlay's own content types use too.
- **`Entry`** — the generic record behind every content type an admin defines in the
  console (D17), with the same block tree, history and workflow.
- **Blocks** — one `Kiln.Block` module per type in `lib/kiln_cms/blocks/` (rich text,
  heading, image, gallery, quote, embed, columns, form and more), each discriminated by its
  `_type` attribute; plugins add their own.
- **Custom fields** — admin-defined fields on any content type, with validation, layout
  (tabs, fieldsets, columns) and a choice of editor input; see
  [Extending the content model](docs/extending-content.md).
- **`MediaItem`** — media-library metadata (binary lives in object storage).

## Getting started

Prerequisites: Elixir 1.20+ / OTP 29+, Node.js 22, Docker (for Postgres). `.tool-versions`
holds the exact pair CI and the release image build on, so `asdf install` (or
`mise install`) gives you that toolchain; anything newer works for development.

```bash
# 1. Start Postgres (only required service; optional infra via profiles)
docker compose up -d postgres
#    docker compose --profile cache   up -d   # + Dragonfly
#    docker compose --profile search  up -d   # + Meilisearch
#    docker compose --profile storage up -d   # + MinIO

# 2. Install deps, create DB, run Ash migrations
mix setup            # deps.get + ash.setup + assets.setup
#   (or: mix deps.get && mix ash.setup && mix assets.setup)

# 3. Run
mix phx.server
```

### Optional: semantic search (`KILN_ML=1`)

`mix setup` used to fetch **773 MB** of dependencies. It now fetches **102 MB**.
The difference is Bumblebee, Nx and **EXLA** — `deps/exla` alone is 666 MB, 86%
of the old tree, and a machine that has never built it also downloads a 110 MB
prebuilt XLA archive. Those three exist to back **semantic search**, which ships
**disabled** (`config :kiln_cms, KilnCMS.Search, semantic: false`), so the
default build no longer fetches them at all (#1321). `mix setup` prints one line
saying so.

Everything else works unchanged. The semantic path degrades rather than
disappearing: the adapters still exist and return `{:error, …}`, hybrid search
falls back to its keyword legs, and an install that has set `semantic: true`
without the stack is told so once at boot.

To build *with* it — this is the 671 MB the default build skips, and about a
minute of extra compiling:

```bash
KILN_ML=1 mix deps.get
KILN_ML=1 mix compile
```

Keep `KILN_ML=1` exported for every `mix` invocation afterwards (including
`mix phx.server` and `mix test`), then turn the feature on with
`semantic: true` and run `mix kiln.embed_all` once. See
[`docs/semantic-search-plan.md`](docs/semantic-search-plan.md).

Then visit:

- App: <http://localhost:4000>
- Admin: <http://localhost:4000/admin>
- GraphQL playground: <http://localhost:4000/gql/playground>
- JSON:API Swagger UI: <http://localhost:4000/api/json/swaggerui>

## Creating an admin user

The `role` attribute (`:admin`/`:editor`/`:viewer`) can **not** be set through
self-registration — `register_with_password` always lands on `:viewer` so signup
can never escalate privileges. Registering does not sign the person in either:
everyone who registers is told to check their email and sent to `/sign-in`.
Admins are seeded directly or promoted by an existing admin.

**Development.** The seed script ([`priv/repo/seeds.exs`](priv/repo/seeds.exs))
creates a pre-confirmed admin and editor. It runs automatically as part of
`mix setup`, or on its own:

```bash
mix run priv/repo/seeds.exs
```

Default dev credentials are `admin@kiln.test` / `kilnadmin123`. Override them
(this is how you bootstrap a real admin) with env vars — the script is
idempotent, so it's safe to re-run:

```bash
ADMIN_EMAIL=you@example.com ADMIN_PASSWORD='a-strong-password' \
  mix run priv/repo/seeds.exs
```

On an instance that already has an admin, each account the script adds is
recorded in the security log, and a new admin raises the `new_admin` alert. An
account that already exists keeps its role: the script prints the role it has,
and skips any missing demo content if `ADMIN_EMAIL` isn't an admin. Change its
role under **Accounts** (`/editor/accounts`), or, if there is no admin yet,
create one at `/setup` with another email address.

| Variable | Default | Purpose |
|----------|---------|---------|
| `ADMIN_EMAIL` | `admin@kiln.test` | Email for the seeded admin account. |
| `ADMIN_PASSWORD` | `kilnadmin123` | Password for the seeded admin account. |
| `EDITOR_EMAIL` | `editor@kiln.test` | Email for the seeded editor account. |
| `EDITOR_PASSWORD` | `kilneditor123` | Password for the seeded editor account. |

**Production — bootstrap the first admin.** Visit **`/setup`** on a fresh
instance: a three-step wizard creates the first admin (and, optionally, names
the site and picks its theme), then disappears permanently once any admin
exists. No shell required.

The release-shell path below still works — for headless bootstrap, or an
instance whose `/setup` was raced shut. A production OTP release has no
`iex`/`mix` — drive it through the generated `bin/kiln_cms` scripts (in Docker
they live at `/app/bin/kiln_cms`). With no existing admin to authorize the
promotion, run the admin-only `:manage_access` action with `authorize?: false`.

Attach an IEx shell to the **running** node (`remote` connects to the live,
fully-started app — repo included):

```bash
/app/bin/kiln_cms remote
```

```elixir
alias KilnCMS.Accounts

user = Accounts.get_user_by_email!("you@example.com", authorize?: false)
Accounts.manage_user_access!(user, %{role: :admin}, authorize?: false)
```

Or run it one-shot without an interactive shell via `rpc` (executes on the live
node, prints the result, exits):

```bash
/app/bin/kiln_cms rpc 'KilnCMS.Accounts.manage_user_access!(KilnCMS.Accounts.get_user_by_email!("you@example.com", authorize?: false), %{role: :admin}, authorize?: false)'
```

> Use **straight** ASCII quotes (`"you@example.com"`) — smart/curly quotes
> (`“ ”`) are a syntax error in Elixir.

Both `remote` and `rpc` need a running node — they connect to the live release.
On Docker, `docker exec -it <container> /app/bin/kiln_cms remote`; on Fly.io,
`fly ssh console` then the same command. (`bin/kiln_cms eval` boots a separate,
non-serving instance and does **not** auto-start the repo, so prefer `remote`/`rpc`
for this.)

Once one admin exists, promote further users through the editor UI / API as that
admin actor — no `authorize?: false` needed.

## Delivery

KilnCMS serves its **public website itself**, with Phoenix LiveView and
controllers — `KilnCMSWeb.ContentController` renders pages (`/<slug>`), the blog
(`/blog`, `/blog/<slug>`), on-site search (`/search`), and locale-prefixed
variants (`/fr/...`) straight from published content. There is no separate
frontend build to deploy; the app is the site.

The same content is also **world-readable over headless APIs** for external or
mobile consumers: `GET /api/content/:type/:slug` (the v2 fired-artifact API —
structured `json`, `json_ld`, or pre-rendered `web` HTML), `GET /sitemap.xml`
for enumeration, `POST /gql` (GraphQL), and the JSON:API at `/api/json`. See
[`docs/headless-consumer-guide.md`](docs/headless-consumer-guide.md) for which
surface to use, and [`examples/`](https://github.com/The-Verscienta/kiln_cms/tree/main/examples) for a runnable headless integration
(an optional Astro example — **not** the reference frontend; the LiveView site
above is).

**API docs:** a published OpenAPI 3 spec (`/api/json/open_api`) and interactive
Swagger UI (`/api/json/swaggerui`), served in dev and **off in production by
default** — set `API_DOCS_ENABLED=true` to publish them (#567). Start at
[`docs/api.md`](docs/api.md) — the full reference for authentication, the JSON:API
content endpoints, GraphQL, webhooks, preview tokens and rate limits. New to the
headless surfaces? [`docs/headless-consumer-guide.md`](docs/headless-consumer-guide.md)
is a decision tree for picking the right surface and knowing what JSON shape each
one returns.

## Working with Ash

```bash
mix ash.codegen <name>   # generate migrations after changing resources
mix ash.migrate          # run pending migrations
mix ash.setup            # create DB + run migrations
```

## Deployment

**One-click:** [![Deploy to Render](https://render.com/images/deploy-to-render-button.svg)](https://render.com/deploy?repo=https://github.com/The-Verscienta/kiln_cms)
— or Railway, Fly.io and DigitalOcean. Each runs the published image with a
database and persistent media; [`docs/deploy-platforms.md`](docs/deploy-platforms.md)
has the steps, costs and caveats for all four.

**[`docs/deploy.md`](docs/deploy.md) is the deploy guide** — required
environment (`DATABASE_URL`, `SECRET_KEY_BASE`, `TOKEN_SIGNING_SECRET` raise
on boot; `PHX_HOST`/`PHX_SERVER`), building the image, what runs at boot
(migrations, then the server), which health endpoint to point what at (`/live`
for restarts, `/up` for routing), the first-admin bootstrap, backups, and the
optional infrastructure. [`docker-compose.prod.yml`](docker-compose.prod.yml)
is a reference production stack (app + Postgres, with MinIO / Meilisearch /
Dragonfly behind profiles).

The multi-stage [`Dockerfile`](https://github.com/The-Verscienta/kiln_cms/blob/main/Dockerfile)
builds an OTP release and includes **libvips** in the runtime image for image
processing; it runs anywhere that runs a container — this project's own
production is a manual Coolify Redeploy on one VPS, and Fly.io/Render/Kubernetes
work the same way.

Performance SLOs, Oban queue/`POOL_SIZE` tuning, and load-test recipes are in
[`docs/performance.md`](docs/performance.md).

### Staging / preview environments

Stand up a throwaway copy of production content to rehearse an upgrade or review a
change, then throw it away. `./scripts/staging.sh up` clones the production database,
migrates it, and **scrubs it of personal data and outbound secrets** (reusing the
GDPR-erasure `:anonymize` action) so the copy is safe to run somewhere less
locked-down. See [`docs/staging-environments.md`](docs/staging-environments.md) for
the one-command flow, the Docker/Coolify recipe, and the safety guards, and
[`docs/deploy-staging.md`](docs/deploy-staging.md) for the deploy/operator checklist.

### Write API + visual editing

The write-capable headless APIs (#330) and the visual-editing bridge / Presentation
console (#355) deploy on a plain Redeploy — no migration, no `POOL_SIZE` change, no
required secret. Two conscious calls: the headless surface is now **writable** by
`:read_write` API keys (audit them), and the bridge is inert cross-origin until you
set `CORS_ORIGINS` (+ `PRESENTATION_PREVIEW_URL`). See
[`docs/deploy-write-visual-editing.md`](docs/deploy-write-visual-editing.md) for the
checklist and [`docs/visual-editing-bridge.md`](docs/visual-editing-bridge.md) for
the front-end integration guide.

### Production hardening checklist

- **`dev_routes` must stay off.** It is only set in `config/dev.exs`; `config/prod.exs`
  sets it `false` explicitly and the app **refuses to boot** if a `:prod` release has it
  enabled (it would expose `/admin`, LiveDashboard, and the Swoosh mailbox unauthenticated).
  The same goes for `mailbox_preview`, the narrower flag `config/e2e.exs` uses to mount
  only the Swoosh mailbox for the browser suite.
- **Database TLS is on by default.** The Postgres connection uses `ssl: true`; set
  `DATABASE_SSL=false` only for a provider that cannot offer TLS. Point
  `DATABASE_SSL_CACERTFILE` at the provider CA bundle to verify the server certificate
  (otherwise the connection is encrypted but uses `verify_none`).
- **Behind a reverse proxy** — Coolify, Traefik, nginx, a cloud load balancer — set
  `TRUSTED_PROXIES` (comma-separated CIDRs, e.g. `172.18.0.0/16`) so rate limiting keys
  on the real client IP from `X-Forwarded-For` instead of the proxy address. List every
  hop, private addresses included, and set `TRUSTED_PROXY_HEADER` if your proxy writes a
  different header. With
  no proxy, load balancer or CDN in front, set `TRUSTED_PROXIES` to `none`.
  Unset *behind* a proxy, every request looks like it came from the proxy, so every
  rate-limit bucket collapses into one counter for the entire internet: one
  noisy client exhausts `:auth` (40/min) for everybody, and the per-IP brute-force
  protection on `/sign-in` stops being per-IP. Nothing errors — the app logs a warning
  once per node the first time a forwarded request arrives while this is unset (#564).
- **Invite-only mode:** set `config :kiln_cms, :registration_enabled, false` to disable
  open `/register` self-signup (the registration action is gated, not just the UI link).
  To keep sign-up open but decide who gets in, a site admin turns on registration
  approval instead ([Approving registrations](docs/account-administration.md#approving-registrations)).
  To close sign-up on one site without a rebuild, a site admin ticks **Close registration on
  this site** on **Registrations**
  ([Close registration on a site](docs/account-administration.md#close-registration-on-a-site)).
- **Check what is still off.** **Organization → Security posture** lists which security
  settings are on for a site and what to fix first; platform admins also see the
  installation's checks ([`docs/security-posture.md`](docs/security-posture.md)).
  **Organization → Security alerts** chooses which events email a site's admins, and
  can also post them to a Slack channel through a webhook
  ([`docs/security-alerts.md`](docs/security-alerts.md)), and the security log records
  them ([`docs/security-events.md`](docs/security-events.md)).
- **Require two-step sign-in.** **Organization → Two-step sign-in** (`/editor/two-factor`)
  requires a second factor of a site's administrators, its editors and administrators,
  or everyone, with a grace period. People it holds set theirs up on the main host (`PHX_HOST`), so that address
  must be reachable by them
  ([`docs/two-factor-auth.md`](docs/two-factor-auth.md#requiring-two-step-sign-in-on-a-site)).

## Security

**Found a vulnerability? Do not open a public issue.** Report it privately
through this repository's [Security tab](https://github.com/The-Verscienta/kiln_cms/security)
→ **Report a vulnerability**. The full policy — what is in scope, which
release lines are supported, and what to expect after
you report — is [`.github/SECURITY.md`](https://github.com/The-Verscienta/kiln_cms/blob/main/.github/SECURITY.md),
also published at [kilncms.dev/security](https://kilncms.dev/security) with
every security notice issued for Kiln. Follow the
[security notices feed](https://kilncms.dev/security-notices/feed.xml) to hear
about the next one.

<!-- That link is deliberately a full URL, not a relative path: `.github/` is
     outside ExDoc's `extras`, so `[...](.github/SECURITY.md)` fails the
     `mix docs --warnings-as-errors` CI job. Same reason as the Dockerfile
     link above. -->

Hardening a deployment is a different question, answered by the
[production hardening checklist](#production-hardening-checklist) above.
Background on the trust boundaries and the attacks the design assumes:
[`docs/threat-model.md`](docs/threat-model.md).

## Status & next steps

Bootstrapped & verified (compiling, migrating, serving):

- Phoenix 1.8 + Ash 3 core, CMS domain (Page/Post/MediaItem + embedded blocks)
- AshPaperTrail history + AshStateMachine publishing workflow
- JSON:API + GraphQL + AshAdmin
- **AshAuthentication** — Accounts domain, User/Token, password strategy, `/sign-in`
  + `/register`, plus a `role` attribute (`:admin`/`:editor`/`:viewer`, defaults to
  `:viewer`) for RBAC
- **Oban** (Postgres-backed, no Redis) + **AshOban** wired into the supervision tree
- Docker infra (Postgres default; Dragonfly/Meilisearch/MinIO optional profiles)
- **Search** — Postgres full-text + optional semantic/hybrid (pgvector) and an
  optional **Meilisearch** backend, both feature-flagged off by default
  ([`docs/meilisearch.md`](docs/meilisearch.md))

Now wired: **magic-link** auth, **Ash policies** enforcing the RBAC roles on every
resource, the media upload/variant pipeline (libvips), the **TipTap LiveView editor**
with real-time visual preview and collaborative locking, and headless GraphQL + JSON:API
delivery. The sign-in screens use Kiln's own components (`KilnCMSWeb.AuthOverrides`);
DaisyUI is gone.

Since 1.9, also: a security posture page, a security log and security alerts
for each site ([`docs/security-posture.md`](docs/security-posture.md)); registration
approval and email invitations
([`docs/account-administration.md`](docs/account-administration.md)); in-app backups
with a History view, cancel and resume ([`docs/backups.md`](docs/backups.md)); custom
fields with value constraints, layout and editor inputs
([`docs/extending-content.md`](docs/extending-content.md)); human verification on
sign-in, registration and public forms ([`docs/human-verification.md`](docs/human-verification.md));
and the delivery schema as OpenAPI components
([`docs/native-apps.md`](docs/native-apps.md#generate-from-openapi-components)).

Since 1.10, also: a site can require two-step sign-in of its admins, its editors and
admins, or everyone ([`docs/two-factor-auth.md`](docs/two-factor-auth.md#requiring-two-step-sign-in-on-a-site));
platform admins schedule backups in the app, daily to monthly, with how many to keep
([`docs/backups.md`](docs/backups.md#schedule-backups-in-the-app)); a reference field
can limit which records may be picked, and let editors create a missing one as a draft
from the field
([`docs/extending-content.md`](docs/extending-content.md#limit-what-can-be-picked)); and
security alerts can be posted to a Slack channel
([`docs/security-alerts.md`](docs/security-alerts.md#send-alerts-to-slack)).

Since 1.11, also: a Flexible content field, an ordered list of items of different
kinds edited as cards
([`docs/extending-content.md`](docs/extending-content.md#build-flexible-content-in-the-admin)),
a built-in address field, and record titles built from a content type's fields
([`docs/extending-content.md`](docs/extending-content.md#build-record-titles-from-fields));
in-app backups sent to several destinations, S3-compatible storage among them, with
uploads that resume and a Re-send for a backup that reached only some
([`docs/backups.md`](docs/backups.md#send-backups-to-several-destinations)); and a bell
notice and an email to a site's admins when one of its webhooks stops getting through
([`docs/webhooks.md`](docs/webhooks.md#failure-alerts)).

Since 1.12, also: in-app backups sent to any SSH server over SFTP, with a password or
a key and a host key a platform admin confirms first
([`docs/backups.md`](docs/backups.md#back-up-to-an-sftp-server)); plugin field types
that hold lists, like the built-in ones
([`docs/extending-content.md`](docs/extending-content.md#let-a-plugin-field-type-take-a-list));
`GET /api/site`, the site's name, X handle and default share image for a headless
front end's link previews ([`docs/api.md`](docs/api.md#site-defaults)); tools on `/mcp`
to read, create and update links between records ([`docs/mcp.md`](docs/mcp.md#tools));
and `GET /api/security/plugin-health`, each installed plugin's health as JSON for
monitoring
([`docs/security-posture.md`](docs/security-posture.md#monitor-each-plugin-from-a-script)).
Signed-out content pages now load a small `public.js` instead of the console's script
([`docs/frontend-assets.md`](docs/frontend-assets.md#which-script-a-page-loads)).

Since 1.13, also: a custom field's text, a Flexible content field's items included, can
go into the Markdown and JSON-LD that answer engines read
([`docs/extending-content.md`](docs/extending-content.md#put-custom-field-text-in-the-ai-readable-outputs));
a Flexible content field can be searchable, and version history lists its items one by
one ([`docs/extending-content.md`](docs/extending-content.md#search-a-flexible-field-and-read-its-history));
a conditional field can test text with contains, starts with and ends with
([`docs/extending-content.md`](docs/extending-content.md#make-a-field-conditional));
the address field follows the chosen country, with its own labels and a list of its
states, provinces or prefectures
([`docs/extending-content.md`](docs/extending-content.md#address-fields)); and over
`/mcp` a published record is edited in its working copy, for a person to publish
([`docs/mcp.md`](docs/mcp.md#live-records)).

Since 1.14, also: a form field shown or hidden by earlier answers
([`docs/forms.md`](docs/forms.md#show-or-hide-a-field-based-on-an-earlier-answer)), and
a form that sends visitors to another page after they submit
([`docs/forms.md`](docs/forms.md#send-visitors-to-another-page-after-they-submit));
an optional check of administrators' passwords against known breaches as they sign in
([`docs/account-administration.md`](docs/account-administration.md#check-administrator-passwords-at-sign-in));
signing out everyone on every site at once
([`docs/account-administration.md`](docs/account-administration.md#sign-everyone-out-on-every-site));
backups from the command line with `bin/backup`, including a read-only check of a backup
before a restore ([`docs/backup-cli.md`](docs/backup-cli.md)); and, in the app, a backup's
files and log to download, reports by email and bell, a ping to an outside check after
each scheduled backup, and a database backup before each boot that migrates
([`docs/backups.md`](docs/backups.md#backups-before-risky-operations-2228)). The
Accessibility panel warns about a video with no captions
([`docs/advisories.md`](docs/advisories.md#what-videocaptions-can-and-cannot-see)), and a
second in-tree overlay, `projects/rankscore`, imports articles from RankScore as posts
([`projects/rankscore/README.md`](https://github.com/The-Verscienta/kiln_cms/blob/main/projects/rankscore/README.md)).

Since 1.15, also: redirects added and removed over JSON:API and GraphQL, for example to
carry a migrated site's old URLs ([`docs/json-api.md`](docs/json-api.md#managing-redirects));
and a database restore with `scripts/restore.sh` holds every staff account but the one
admin you name, for you to let the others back in one by one
([`docs/account-administration.md`](docs/account-administration.md#approve-accounts-held-after-a-restore)).

Since 1.16, also: in-app backups sent to a Nextcloud, a NAS or any other WebDAV server
over HTTPS ([`docs/backups.md`](docs/backups.md#back-up-to-a-webdav-server)), and a
setup page that takes a new deployment to its first verified off-site backup
([`docs/backups.md`](docs/backups.md#set-up-backups)); forms that open and close on a
schedule ([`docs/forms.md`](docs/forms.md#open-and-close-a-form-on-a-schedule)), cap
their entries ([`docs/forms.md`](docs/forms.md#limit-how-many-entries-a-form-takes)) and
split into steps ([`docs/forms.md`](docs/forms.md#split-a-form-into-steps)); IndexNow
submissions on publish ([`docs/seo.md`](docs/seo.md#indexnow)), an SEO bulk editor
([`docs/seo.md`](docs/seo.md#bulk-editing)) and per-site robots.txt rules with AI crawler
opt-outs ([`docs/seo.md`](docs/seo.md#opt-out-of-ai-crawlers)); a check of whether the connections
Kiln opens offer post-quantum key exchange
([`docs/security-posture.md`](docs/security-posture.md#post-quantum-key-exchange)); MCP
tools for tags and categories, menus, redirects, the media library and version history
([`docs/mcp.md`](docs/mcp.md#tools)); and site admins inviting editors and viewers to
their own site
([`docs/account-administration.md`](docs/account-administration.md#invite-someone-as-a-site-admin)).

What 1.17 and 1.18 added is in their What's new guides
([1.17](docs/whats-new/v1.17.md), [1.18](docs/whats-new/v1.18.md)).

Since 1.19, also: published content signed with post-quantum ML-DSA-65 beside RSA, with
a key a platform admin can rotate
([`docs/provenance.md`](docs/provenance.md#manifests-with-two-signatures)); **Rescan**,
which finds backups on your destinations that aren't in History, and a setup step that
makes a backup encryption key
([`docs/backups.md`](docs/backups.md#rescan-for-backups-missing-from-history)); a form
field that takes a file, scanned for malware and kept private
([`docs/forms.md`](docs/forms.md#take-a-file-on-a-form)); a site's own human-verification
keys for its forms
([`docs/human-verification.md`](docs/human-verification.md#a-sites-own-keys)); closing
registration on one site
([`docs/account-administration.md`](docs/account-administration.md#close-registration-on-a-site));
and a signed statement of where each release image was built
([`docs/deploy.md`](docs/deploy.md#verifying-the-published-image)).

Since 1.20, also: a business hours field, with breaks, special dates and hours pasted
in as text, that search engines can read
([`docs/extending-content.md`](docs/extending-content.md#business-hours-fields)); one
special date added to many locations at once
([`docs/extending-content.md`](docs/extending-content.md#add-one-special-date-to-many-locations));
`GET /api/content/:type/:slug/open-now`, which says whether a place is open at this
moment ([`docs/api.md`](docs/api.md#open-now)); a content list view of live pages with
unpublished changes, and **Publish changes** for many of them at once
([`docs/working-copy.md`](docs/working-copy.md#publish-the-changes-of-many-records-at-once));
and webhook URLs encrypted in the database
([`docs/webhooks.md`](docs/webhooks.md#see-or-change-an-endpoint-url)).

> **Note:** clone this project to a path **without spaces**. One dependency,
> `picosat_elixir`, cannot compile under a spaced path such as iCloud Drive's
> `Mobile Documents` (fixed upstream in
> [bitwalker/picosat_elixir#14](https://github.com/bitwalker/picosat_elixir/pull/14),
> not yet released). `mix setup` checks for this before it starts.
