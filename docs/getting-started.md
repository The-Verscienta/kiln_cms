# Getting started

KilnCMS is a CMS that is headless *and* traditional: the same content is served
through JSON:API, GraphQL, MCP and a RAG endpoint, and rendered directly by the
app. It runs on Phoenix · Ash · LiveView · Tailwind · Elixir, with
the **Ash Framework** at its core — resources, not schemas, are the source of
truth for storage, actions, authorization and the publishing state machine.

A KilnCMS install is meant to be *overlaid*, not forked: the reusable core lives
in `lib/`, and a downstream site adds its own content types under `projects/`.

**How that is distributed:** KilnCMS is **not on Hex** and is not consumed as a
dependency. A site pins this repository as a **git submodule** and moves the pin
between tagged releases with `mix kiln.update` — see
[Downstream projects](https://github.com/The-Verscienta/kiln_cms/blob/main/projects/README.md) for the layout,
[Releasing](releasing.md#updating-a-project-to-a-release) for the update flow,
and the [status section of the Overview](https://github.com/The-Verscienta/kiln_cms#status--maturity)
for what 1.0 promises about the surfaces you would build against. A prebuilt core image
is also published on each release tag
(`docker pull ghcr.io/the-verscienta/kiln_cms:latest`) if you want to run it
without a checkout.

This page is the landing page for `mix docs` and the orientation path for a new
contributor. It points at the right guide rather than restating it.

## 1. Run it locally

Prerequisites: Elixir 1.20+ / OTP 29+, Docker (for Postgres), Node.js 22
(`.tool-versions` pins 22.23.5). The
full list, for running, building and developing, is in
[system-requirements.md](system-requirements.md).

`.tool-versions` pins the exact Elixir/OTP that CI and the release image build
on — `asdf install` (or `mise install`) reproduces it. Developing on something
newer is fine and expected; `mix kiln.toolchain.check` compares the *declared*
versions to each other, never to the one you are running.

```bash
docker compose up -d postgres   # the only required service
mix setup                       # deps.get + ash.setup + assets.setup + npm install
mix phx.server
```

`mix setup` seeds a demo admin and editor. The full setup — optional infra
profiles for cache, search and object storage, plus the environment quirks that
bite people (PATH, a path with a space in it, the opt-in ML stack) — is in
[Overview](https://github.com/The-Verscienta/kiln_cms/blob/main/README.md)
and [Contributing](../CONTRIBUTING.md).

On a **production** instance nothing is seeded: visit `/setup` while the site
has no admin and a short wizard creates the first one (see
[Deploy](deploy.md)).

Once it boots, the surfaces worth opening:

| URL | What it is |
|-----|-----------|
| `/` | the delivered site |
| `/editor` | the authoring UI — this is the product |
| `/admin` | AshAdmin raw CRUD (dev only) |
| `/gql` · `/gql/playground` | GraphQL endpoint; the GraphiQL playground is dev only (production serves the endpoint alone) |
| `/api/json/swaggerui` | JSON:API browser over the OpenAPI spec (dev/test; `API_DOCS_ENABLED` in prod) |
| `/mcp` | the MCP endpoint for LLM authoring |

## 2. Read the architecture

- **`lib/kiln_cms/`** — the domain, split by concern: `cms/` (content, blocks,
  taxonomy), `accounts/`, `media/`, `search/`, `firing/` (publishing to served
  artifacts), `analytics/`, `mail/`, and so on. Each has a matching Ash domain
  module beside it (`cms.ex`, `accounts.ex`, …).
- **`lib/kiln_cms_web/`** — endpoint, router, LiveViews (`*Live`), controllers
  and the component kit.
- **`sdk/kiln_plugin/`** — the extension points a downstream project or plugin
  builds against: `Kiln.Plugin`, `Kiln.Block`, `Kiln.FieldType`,
  `Kiln.Advisory`, since `kiln_plugin` 1.4 `Kiln.Challenge.Provider` and
  `Kiln.Security.Check`, since 1.5 `Kiln.BackupDestination`, and since 1.6
  field types that hold lists (the `multiple?` callback), published to
  Hex as `kiln_plugin`. **`lib/kiln/`**
  holds the core side: the plugin registry and its health checks,
  `Kiln.Version`, `Kiln.Updates`, `Kiln.SecurityNotices`.
- **`projects/`** — downstream overlays. `projects/example/` is the worked
  example, and `projects/rankscore/` imports articles from RankScore as posts
  ([its README](https://github.com/The-Verscienta/kiln_cms/blob/main/projects/rankscore/README.md));
  both stay dormant until a site activates them. A plugin shipped as a Mix
  dependency is installed through the overlay's git-ignored
  `config/project_deps.exs`, not the core's `mix.exs` (see [Downstream projects](https://github.com/The-Verscienta/kiln_cms/blob/main/projects/README.md)).
- **`lib/mix/tasks/`** — the operator surface (`mix kiln.*`).

Read the resource modules before changing behaviour — `lib/kiln_cms/cms/content.ex`
is the centre of gravity. Its policies, state machine and paper-trail history are
declarative, so the module *is* the specification.

## 3. Find the right guide

[Right, everywhere, provably](right-everywhere-provably.md) says what Kiln is
for: corrections that reach every consumer in seconds, with a signed record of
what readers saw. For what to read first as an editor, a developer building on
Kiln's APIs, or an operator running a site, follow
[Reading paths by role](reading-paths.md). It is the one list of those, and
the kilncms.dev `/docs` index shows the same tracks.

New in 1.20, each in the guide for its area:
[business hours fields](extending-content.md#business-hours-fields),
[one special date for many locations at once](extending-content.md#add-one-special-date-to-many-locations),
[whether a place is open now, over the API](api.md#open-now),
[a list of live pages with unpublished changes](working-copy.md#using-it),
and [publishing the changes of many records at once](working-copy.md#publish-the-changes-of-many-records-at-once).

New in 1.18, each in the guide for its area:
[checking that a page really shows a change](webhooks.md#check-that-the-page-really-changed),
[encrypting backups](backups.md#encrypting-backups),
[API keys limited to your server's networks](account-administration.md#give-an-app-or-service-an-api-key),
[turning away registrations nobody confirms](account-administration.md#turn-away-unconfirmed-registrations-automatically),
[confirming a narrower admin allowlist](admin-allowlist.md#confirming-a-change-that-narrows-the-list),
[person fields that hold several people](extending-content.md#let-a-person-field-hold-several-people),
[lists in formulas](extending-content.md#read-a-list-in-a-formula),
and [redirects as CSV](seo.md#export-and-import-redirects-as-csv).

New in 1.16, each in the guide for its area:
[the backups setup page](backups.md#set-up-backups),
[backups sent to a WebDAV server](backups.md#back-up-to-a-webdav-server),
[opening and closing a form on a schedule](forms.md#open-and-close-a-form-on-a-schedule),
[limiting a form's entries](forms.md#limit-how-many-entries-a-form-takes),
[splitting a form into steps](forms.md#split-a-form-into-steps),
[IndexNow](seo.md#indexnow),
[the SEO bulk editor](seo.md#bulk-editing),
[robots.txt rules and AI crawler opt-outs](seo.md#opt-out-of-ai-crawlers),
[checking for post-quantum key exchange](security-posture.md#post-quantum-key-exchange),
[`/mcp` tools for taxonomy, menus, redirects, media and version history](mcp.md#tools),
and [site admins inviting to their own site](account-administration.md#invite-someone-as-a-site-admin).

New in 1.15, each in the guide for its area:
[managing redirects over the API](json-api.md#managing-redirects),
and [approving the accounts a restore holds](account-administration.md#approve-accounts-held-after-a-restore).

New in 1.14, each in the guide for its area:
[form fields shown or hidden by earlier answers](forms.md#show-or-hide-a-field-based-on-an-earlier-answer),
[sending visitors to another page after a form](forms.md#send-visitors-to-another-page-after-they-submit),
[checking administrators' passwords against breaches at sign-in](account-administration.md#check-administrator-passwords-at-sign-in),
[signing out everyone on every site](account-administration.md#sign-everyone-out-on-every-site),
[backups from the command line](backup-cli.md),
[backup reports and alerts](backups.md#reports-and-alerts-2229),
[a database backup before each boot that migrates](backups.md#backups-before-risky-operations-2228),
and [the Accessibility panel's check for videos with no captions](advisories.md#what-videocaptions-can-and-cannot-see).

New in 1.12, each in the guide for its area:
[backups sent to an SFTP server](backups.md#back-up-to-an-sftp-server),
[plugin field types that hold lists](extending-content.md#let-a-plugin-field-type-take-a-list),
[`GET /api/site` for a headless front end's link previews](api.md#site-defaults),
[`/mcp` tools for the links between records](mcp.md#tools),
and [`GET /api/security/plugin-health` for monitoring plugins](security-posture.md#monitor-each-plugin-from-a-script).

Working on Kiln itself needs a few more:

| You want to… | Read |
|--------------|------|
| Know the workflow and the rules | [Contributing](../CONTRIBUTING.md) |
| Understand who can do what | [Authorization policy matrix](policy-matrix.md) — the rule behind every resource policy |
| Style the admin UI | [Design language](design-language.md), [Design system](design-system.md), [Frontend assets](frontend-assets.md) |
| Cut a release | [Releasing Kiln](releasing.md) |
| Assess its security posture | [Threat model](threat-model.md), [Data flows & retention](data-flows.md) |

Everything else is in the sidebar, grouped by subject. The **Contributing to
Kiln** group holds the pages above that are about working on Kiln rather than
using it (Contributing, Releasing, Beta testing, the design language and
system, Frontend assets); kilncms.dev publishes it as the last section of
`/docs`. Five groups are archives rather than guidance, and stay off
kilncms.dev: **Design notes & decision records** holds the plans behind
shipped features and design notes such as the governance chain's fold order;
**Architecture decisions** holds the decision records; **Audits & release
checklists** holds point-in-time material that was true on its date and is
kept for the record; **Release history** holds the long-form release notes;
and **Project history** holds the changelog, the original project plans and
the example, project and client READMEs.

## 4. Make a change

1. Branch off `main`.
2. Model in Ash. If you change a resource's attributes or actions, regenerate
   migrations and snapshots — never hand-write them:

   ```bash
   mix ash.codegen <short_name>
   ```

   Commit the generated `priv/repo/migrations/*` and `priv/resource_snapshots/*`
   with your code; CI fails on drift via `mix ash.codegen --check`.
3. Every action gets a domain code interface, and every resource gets policies.
   Policy changes need policy tests — see the existing `*_policies_test.exs`.
4. Run the gate:

   ```bash
   mix format
   mix precommit
   ```

   If you touched a file containing `gettext(...)`, also run
   `mix gettext.extract --merge && git diff --exit-code -- priv/gettext` — that
   gate is CI-only and drifting line references alone will fail it.

[Contributing](../CONTRIBUTING.md) has the full workflow, the reasoning behind
each rule, and the commit and PR conventions.

## 5. Build these docs

```bash
mix docs
open doc/index.html
```

The output covers every module in `lib/` plus every guide under `docs/`. CI
builds it too, so a renamed guide or a dead cross-reference fails a check
instead of rotting.
