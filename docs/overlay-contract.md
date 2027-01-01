# The overlay contract

What a `projects/<name>/` subproject may rely on, what it may not, and what
happens when something it relies on has to change.

Two other documents already own neighbouring ground, and this one does not
repeat them: [Downstream projects](https://github.com/The-Verscienta/kiln_cms/blob/main/projects/README.md) describes the
*mechanics* — how an overlay attaches, how it is activated and built — and
[`CHANGELOG.md`](../CHANGELOG.md) defines what major, minor and patch *mean*
here. The question neither answers is the one a team has to answer before
pinning a CMS core to their product: **which surfaces does the major-bump
promise actually cover?** That is this document.

The promise in one sentence: a **minor** release must leave your `projects/`
tree compiling, booting, and reading its own data unchanged. If it cannot, the
release is a **major**, and `mix kiln.update` will refuse to move your pin
without `--allow-major`.

## Every surface, labelled

Every surface of the core carries exactly one of three labels. The sections
after this one argue the overlay contract in detail; this table is the
summary, and the README carries the same table word for word.

<!-- surface-labels:start -->
<!-- This table appears twice, in README.md and in docs/overlay-contract.md,
     and test/kiln_cms/docs/surface_labels_test.exs fails when the copies
     differ. Edit both. -->

| Label | What it means | Surfaces |
|---|---|---|
| **Covered** | A rename, a removal or a change of meaning needs a major release and goes through the deprecation path. Additions are not breaking | The overlay contract: the `KilnCMS.CMS.Content` options and the two `*_pattern` token vocabularies; the `__kiln_*__/0` functions; the workflow action names on a content resource; the merge-argument convention; `Kiln.Plugin` callbacks; `Kiln.Block` and its DSL, the `_type` and `_version` attributes, `Kiln.Block.Renderer` and `Kiln.Block.Info`; `Kiln.FieldType`; `Kiln.Advisory` and `Kiln.Forms.SpamCheck`; `Kiln.SafeFetch`; `Kiln.Plugins`, `Kiln.Version`, `Kiln.Updates` and `Kiln.Tokens`; `KilnCMS.Blocks`, `KilnCMS.Blocks.Upcaster` and `KilnCMS.CMS.ContentTypes`; `KilnCMS.Firing.refire/3` and `refire!/3`; `KilnCMS.Migrations`; `KilnCMS.SchemaExport` and `KilnCMS.Branding`; `KilnCMSWeb.PluginRouter` and `KilnCMSWeb.AshJsonApiRouter`; the config keys; the build conventions; the `public-*` CSS hook classes; the documented environment variables; `mix kiln.update` with its documented flags, `mix kiln.plugins.doctor` and `mix kiln.search.check`. Over HTTP, under the [API guide](api.md)'s own, stricter policy: `/api/json` and `/gql`, reads and documented writes; `/api/auth/sign_in` and `/api/auth/recovery`; `/api/keys/rotate`; `/api/security/posture`, `/api/security/plugin-health` and `/api/security/plugin-health/check` (each additive only, under its own `version`); `/api/content/:type/:slug`, `/api/content/:type/:slug/open-now` and `/api/content/:type/:id/revisions`; `/api/sync` and `/api/feed` (its event names, `data` fields and `busy` / `reset` reasons; ids are opaque); `/api/search` (the request and the response, not the order); `/api/resolve`; `/api/menus` and `/api/menus/:key`; `/api/ask`; `/api/locales`; `/api/site` (its three keys, each always present); `/api/schema`; `/api/provenance/verify/:type/:slug`, `/api/provenance/:type/:slug` and `/api/provenance/public-key` (provenance is on by default since 1.7); `/api/media`, `/api/media/import-url` and `/api/media/uploads[/complete]`; `/api/forms/:slug` and `embed.js`; `/mcp`; `bridge.js`; `/sitemap.xml`, `/news-sitemap.xml`, `/feed.xml` and `/feed.json`; `/preview/:token`; image transform URLs, `/media/:id/t/:ops`; and webhook deliveries: event names, payloads, and the `x-kilncms-webhook-signature` scheme |
| **Covered, off by default** | Not a fourth label. These ship switched off and are **supported when enabled**: bugs in them are fixed like any other, and "off" is a default, not a stability rating. Each one's switch is a covered environment variable or config key, its console screens are internal like every other admin path, and its HTTP surface, where it has one, is covered | AI block assist; the SEO generator; content experiments; oEmbed cards; demo mode; the compliance gates; referrer analytics; SSO (OIDC) and two-factor authentication, both compile-gated; the per-site integrations for AI, search, storage, push, SSO and mail |
| **Internal** | May change in any release, including a patch, without a deprecation | Everything under `KilnCMSWeb.*` except the two routers above: LiveViews, components, the component kit's class names, and the `/editor/...` admin paths, including the per-site integration screens; AshAdmin at `/admin`; `KilnCMS.*` internals not named above (changes, calculations, workers, and anything `@doc false`); the internal write actions a content resource carries for its own bookkeeping; the console's `side-*` classes and admin design tokens; core Oban queue names; search ranking behaviour and its tuning defaults; the generated GraphQL schema module itself, as distinct from the schema it produces; seeds, fixtures, `projects/example/` and `test/support/`; `to_markdown/1` on a block module; a hand-rolled `@behaviour` when a callback is added; every other `mix kiln.*` task, and the code `mix kiln.gen.content` and `mix kiln.gen.plugin` write; `Kiln.Release.UpgradePolicy` and the modules under it, as Elixir functions (what its command reads and writes is Experimental, below) |
| **Experimental** | Incomplete, or resting on a dependency that is not stable yet. May change or be withdrawn in a minor | Semantic and hybrid search and the Meilisearch backend (both feature-flagged off, and the models need a `KILN_ML=1` build); `/api/content/:type/:slug/related`, which is empty without semantic search; the Bumblebee cross-encoder reranker (`rerank: false`; its model path is not exercised in CI); the CRDT collaborative-editing prototype (`:collab_prototype`, dev and test only); GraphQL subscriptions over `/ws/gql` (on, but built on `ash_graphql`'s subscription DSL, which is still beta); the updater's endpoints, `/api/updater/request`, `/api/updater/request/claim` and `/api/updater/reports` (built additive only under a version of their own, but no shipped updater calls them yet); the `bin/upgrade-policy` command's input, output, exit codes and reasons (*The policy command* in `docs/releasing.md`), for the same reason, and built to be frozen once one does |
<!-- surface-labels:end -->

## Covered surfaces

A rename, a removal, or a change of meaning in anything below is a breaking
change and forces a major bump. Additions to these surfaces are not breaking —
for a module that implements a behaviour through its `use` form. A module that
hand-rolls `@behaviour` instead is covered for the callbacks that exist, but a
minor may add one, and that is not a major (see *What a minor may still do to
you*).

| Surface | What is promised |
|---|---|
| `KilnCMS.CMS.Content` options | `:type`, `:plural`, `:table`, `:domain`, `:excerpt?`, `:schema_org_type`, `:slug_pattern`, `:alias_pattern`, `:title_template` (since 1.11, computed titles, #2287: the computed-field language, validated at build time), `:seo_title_pattern`, `:seo_description_pattern`, and since 1.1 `:localization` (field-level localization, #1327; since 1.7 its `shared:` list also accepts `:tags` and `:related`, #1859), keep their names, defaults and meaning. This is the covered subset, not the full option list: `:dynamic?` is core-internal and `:published?` is ignored, deprecated in 0.12 and removed at 1.0 (see *Deprecated surfaces* below) — neither is promised. Since 0.12 an option outside this list and those two warns at compile time, at your `use` line, instead of being silently ignored: a later minor may give that name a meaning. 2.0 makes it a compile error |
| The **two** token vocabularies the `*_pattern` options accept | `KilnCMS.Slug.Pattern` validates `:slug_pattern` and `:alias_pattern`; `KilnCMS.Seo.Pattern` validates the two SEO patterns, and they accept *different* tokens. Both run at build time, so a withdrawn token breaks *your* compile |
| The `__kiln_*__/0` functions the macro injects | The seam between a resource and every core registry. The double underscores read private; they are contract |
| Workflow action names on a content resource | `:read`, `:published`, `:public_by_slug`, `:trashed`, `:create`, `:update`, `:autosave`, `:submit_for_review`, `:return_to_draft`, `:publish`, `:unpublish`, `:archive`, `:unarchive`, `:restore`, `:destroy`. Note `:restore` undoes trashing and `:unarchive` undoes `:archive` — they are not the same inverse |
| The merge-argument convention | `tag_ids` / `add_tag_ids` / `remove_tag_ids`, and `related_<type>_ids` with the same three forms; `remove_*` stays idempotent |
| `Kiln.Plugin` callbacks | All twenty-one (`plug_routes/0`, `challenge_providers/0` and `security_checks/0` since `kiln_plugin` 1.4, `backup_destinations/0` and `staging_scrub/0` since 1.5), their arities and their return shapes, plus the `nav_item`, `admin_route`, `plug_route` and `staging_scrub_entry` types |
| `Kiln.Block` and its DSL | The `block`, `field` and `migrate` entities, their options, the declared field-type vocabulary, and the Kiln-to-Ash type mapping |
| The `_type` and `_version` attributes | Injected on every block, and the discriminator a stored block map is resolved by |
| `Kiln.Block.Renderer` | The `:web`, `:json` and `:json_ld` surfaces, and that an implementation returning `nil` for an unhandled surface is correct |
| `Kiln.Block.Info` | Introspection over a block's definition, version, fields and migrations |
| `Kiln.FieldType` | `cast/2` stays required; the optional callbacks stay optional; `parse_float/1` keeps `Float.parse/1`'s return shape and stays total (it is how a `cast/2` parses a number without inheriting `Float.parse/1`'s toolchain-dependent raise). Since `kiln_plugin` 1.6, a type whose `multiple?/0` answers `true` may hold a list, with `cast/2` run once per item and each item one string or number, and a list field whose type stops answering `true` keeps its stored lists read-only rather than losing them |
| `Kiln.Advisory`, `Kiln.Forms.SpamCheck` | Their `check/1` callbacks, outcome shapes, and registries |
| `Kiln.Plugins`, `Kiln.Version`, `Kiln.Updates`, `Kiln.Tokens` | Their documented functions and return shapes |
| `Kiln.SafeFetch` | Since KilnCMS 1.6 (`kiln_plugin` 1.3, #2047): `get/2`, `head/2`, `post/3` and `request/3`, their documented options and `{:ok, %{status, headers, body}}` / `{:error, reason}` shapes, and the guarantees in its moduledoc — the address checked and pinned, redirects followed only on request and re-checked per hop, the body capped. The wording of `reason` is not covered. This is how a plugin fetches a URL it didn't write; `KilnCMS.SafeFetch`, the core implementation behind it, is not itself covered |
| `KilnCMS.Blocks`, `KilnCMS.Blocks.Upcaster`, `KilnCMS.CMS.ContentTypes` | The registry and dispatch functions an overlay calls |
| `KilnCMS.Firing.refire/3` and `refire!/3` | Re-firing named documents from an overlay (#2048): its arguments, the `:overlay` system actor it admits, its return value, and that each fire cascades to dependents and is announced as `<type>.updated` (webhooks and the CDN purge), as an edit of live content is, with `"reason": "refire"` in the payload (#2463). The job it queues and the queue it runs on are not promised |
| `KilnCMS.Migrations` | The search-vector helpers every content type's hand-written migration calls |
| `KilnCMS.SchemaExport`, `KilnCMS.Branding` | The exported schema shape, and the theme list a preset is selected from |
| `KilnCMSWeb.PluginRouter` | The three route macros |
| `KilnCMSWeb.AshJsonApiRouter` | That a domain registered in `:content_domains` is exposed on the JSON:API surface with no core edit |
| Config keys | `:ash_domains`, `:content_domains`, `:plugins`, `:audiences`, `:mcp_tools`, `config/project.exs` as the import point, and `config/project_deps.exs` as the dependency hook (a list of Mix dependency tuples, locked in `config/project.lock`; no `override:`) (#1967). Since 1.19 the image build fails when that lock is out of date, instead of choosing versions: run `mix deps.get` in the core checkout and commit the lock |
| Build conventions | The `PROJECT` Docker build arg, and that an overlay's `priv/repo/migrations` and `priv/resource_snapshots` merge into the core's `priv/` |
| `public-*` CSS hook classes | Named in [public theming](public-theming.md); site stylesheets and presets both hang off them |
| Environment variables | The name and meaning of every variable in [Environment variables](environment-variables.md). The promise is that a minor leaves your tree *booting*, and a deployment boots from these |
| `mix kiln.update`, `mix kiln.plugins.doctor`, `mix kiln.search.check` | The task names and their documented flags: the checks *Protecting your overlay in CI* below tells your pipeline to run. Every other `mix kiln.*` task is operator or developer tooling, and is not |

Since #1909, `Kiln.Plugin`, `Kiln.Block` and its `Kiln.Block.*` modules,
`Kiln.FieldType`, `Kiln.Tokens`, `Kiln.Advisory` (with its `Context`,
`Finding` and `Body`), `Kiln.Forms.SpamCheck` (with its `Context`),
`Kiln.ImageBackend`, since `kiln_plugin` 1.3 `Kiln.SafeFetch`, since
`kiln_plugin` 1.4 `Kiln.Challenge.Provider` and `Kiln.Security.Check`, and since
`kiln_plugin` 1.5 `Kiln.BackupDestination` (with its `Config`) ship in the [`kiln_plugin`](https://github.com/The-Verscienta/kiln_cms/blob/main/sdk/kiln_plugin/README.md)
package, which the core takes as a `path:` dependency, so that a plugin can
depend on them without depending on the core. The names did not change and
the promises above apply unchanged; an overlay compiles exactly as before.
The package versions on its own (`kiln_plugin-vX.Y.Z`) under the same rule:
minors add, and a major comes only with a core major. `Kiln.Plugins`,
`Kiln.Version`, `Kiln.Updates` and the registries (`Kiln.Advisory.Registry`
among them) stay in the core.

Delivery URLs, GraphQL field names and JSON:API routes are derived from `:type`
and `:plural`, so they inherit the promise above — but the HTTP contract has
its own, stricter policy, including a versioned-prefix migration path. See
*Versioning & stability* in the [API guide](api.md); where
the two documents disagree about an HTTP surface, that one wins.

## Not covered

These may change in any release, including a patch. If your overlay reaches
for one, it is reaching past the contract, and an upgrade may break it without
that counting as a major.

- **Everything under `KilnCMSWeb.*`** except `KilnCMSWeb.PluginRouter` and
  `KilnCMSWeb.AshJsonApiRouter` — LiveViews, components, the component kit's
  class names, and the `/editor/...` admin paths themselves.
- **`KilnCMS.*` internals not named above** — changes, calculations, workers,
  firing internals, and anything marked `@doc false`. The messages broadcast on
  `KilnCMS.Collab.topic/2` (listed in the `KilnCMS.Collab` moduledoc) are
  among them: a release may add one, as #2529 added
  `{:content_lifecycle, event, id}`, so an overlay LiveView that
  subscribes must end its `handle_info/2` with a catch-all clause. 1.9 and the releases
  after it changed several that overlay code calls, each listed under Breaking
  in its changelog:
  - `restore_<type>_version` filters on the record's `lock_version` and
    `state` and increments `lock_version`, so restoring from a struct read
    before a later write fails with `Ash.Error.Changes.StaleRecord`. Read the
    record again before restoring, and keep the struct the restore returns.
  - `purge_<type>` and `purge_media_item` refuse a record that is not in the
    trash (`StaleRecord`); trash it first with `destroy_<type>`. After 1.9.2,
    `purge_media_item` no longer takes an untrashed quarantined item either,
    and `KilnCMS.Media.system/0` may not call it at all (`Forbidden`): the
    media pipeline's purge of a quarantined upload is
    `purge_quarantined_media_item`, which only that actor may run.
    `restore_media_item` refuses an item that is no longer in the trash
    (`StaleRecord`) instead of succeeding.
  - `KilnCMS.Backups.enqueue/1` returns `{:ok, %{status: status, chain: chain}}`
    (`status` is `:started`, `:queued` or `:folded`), not an `Oban.Job`, and
    `KilnCMS.Backups.Worker.run/3` requests a backup and waits for it instead
    of running it inline. Both are deprecated for `KilnCMS.Backups.request/2`,
    which takes the actor asking.
  - `KilnCMS.Accounts.Bootstrap.create_first_admin/1` returns
    `{:ok, user, notices}` (`notices` is `[]` or `[:password_breach]`), not
    `{:ok, user}`.
  - Since 1.11, `:publish_scheduled`, `:unpublish_scheduled` and
    `:archive_scheduled` (`CMS.publish_scheduled_page!` and the like, or your
    own type's `define`) change a record only while its AshOban trigger would
    pick it up: its `scheduled_at`, or its `unpublish_at` with the matching
    `expiry_action`, has passed. On any other record they fail with a
    `StaleRecord` and change nothing. Set the date in the past first, or call
    `:publish`, `:unpublish` or `:archive` to act now
    ([Content lifecycles](content-lifecycles.md#expiry-one-timestamp-three-outcomes)).
  - Since 1.11, `mix kiln.staging.scrub` and `Release.scrub_staging/0` refuse,
    changing nothing, while a domain of your overlay owns a table that needs
    a `staging_scrub/0` entry on its plugin and has none: any table but a
    content type's, and a content type's whose columns look personal.
    Declare each one ([Staging scrub](plugin-extensibility.md#staging-scrub)).
  - Since 1.18, `:update` (`CMS.update_page` and the like, your own types
    included) writes only a record still in the `state` it was read in. After
    `publish_page`, `unpublish_page`, `archive_page` or `unarchive_page`, use
    the record that call returned, or read it again: an update from the older
    struct fails with a `StaleRecord` and changes nothing. In an
    `Ash.bulk_update` such a row is left out of the result instead, with no
    error.
  - Since 1.18, `:publish_scheduled`, `:unpublish_scheduled`,
    `:archive_scheduled`, `:reindex_search_text`, `:set_embedding` and
    `:set_next_occurrence` accept no content field, and the last three refuse an
    editor (`Forbidden`). Write content through `:update`.
  - Since 1.18, a read by an actor below editor returns `custom_fields` with
    only the fields the type defines as public, and refuses a filter or sort on
    the whole map, and since 1.19 on one key inside it. Code that needs the
    stored map reads as an editor, or with `authorize?: false` where no person's
    rights apply.
  - Since 1.19, `KilnCMS.Accounts.Scoping` raises instead of guessing.
    `effective_tier/2`, `field_grant/3`, `permitted?/4` and the rest raise an
    `ArgumentError` for something that names no site, such as a user or a
    content record: pass its `org_id`. They raise `Scoping.LookupError` when the
    membership can't be read (`audiences/2` answers `[]`). A job that must not
    act on a failed read calls `Scoping.fetch_tier/2`, which answers
    `{:ok, tier}` or `{:error, error}` ([Granular RBAC](granular-rbac.md)).
  - Since 1.19, these updates fail with a `StaleRecord` when the struct you pass
    is out of date in a setting the call changes: `CMS.update_type_definition`
    (the slug, alias and SEO patterns and the title template),
    `CMS.update_field_definition` (`name`, `compute`, `default_field`,
    `selection`), and `Accounts.update_role` and
    `Accounts.update_org_membership` (field grants). In a script that makes
    several, pass on the struct each call returns
    ([Patterns follow a rename](extending-content.md#patterns-follow-a-rename)).
  - Since 1.19, `CMS.update_field_definition` refuses a switch from plain to
    formatted text that would change stored values, unless `rewrite_at_most`
    allows the number, as for a change of type.
  - Since 1.19, an entry's parent must be of its own type, and
    `type_definition_id` can't change while the entry has a parent or documents
    beneath it. Move it to the top level first
    ([Change the type of an entry](extending-content.md#change-the-type-of-an-entry)).
  - Since 1.19, every write that changes a document's live `blocks` also writes the
    block event log, `document_events`, in the same transaction. A type of yours is
    logged under its own `:type` if its domain is in `:content_domains`, and not at
    all otherwise. If the log can't be written, the save fails. Only the site's
    admins can read it. A backfill that writes the column in SQL goes around the
    log; the next save records the blocks whole.
  - Since 1.19, `KilnCMS.Search.semantic_neighbours/3` is `semantic_neighbors/3`.
    The old name works and warns when you compile, which fails a build with
    `--warnings-as-errors`.
- **Which image the built-in logo and the home page screenshots are served
  as.** Core renders the stock logo through `KilnCMSWeb.Layouts.brand_mark/1`
  as a right-sized WebP/PNG pair, and the home page screenshots as WebP
  `srcset`s (#2165). A custom `logo_url` is rendered as given. An overlay that
  overrides `home.html.heex`, or renders `brand.logo_url` in its own `<img>`,
  keeps its own markup and does not get these; call `brand_mark/1` to opt in
  (it is `KilnCMSWeb.*`, so its shape is not promised). The `logo_url` value
  in the branding API is unchanged.
- **The console's own `side-*` classes and admin design tokens.** Those are the
  admin skin, and they are re-cut whenever the console is redesigned. Only the
  `public-*` classes on delivery pages are contract.
- **Core Oban queue names**, and the internal write actions a content resource
  carries for its own bookkeeping — the ones outside the workflow set named
  above, which exist to record an embedding, a search reindex, or a published
  version id. One caveat on the queues: the *name space* is shared even though
  individual names are not promised, so a core minor that adds a queue your
  plugin already declares turns `mix kiln.plugins.doctor` red.
- **Search ranking behaviour and its tuning defaults.** New legs and re-tuned
  weights ship in minors; a query's result *order* is not a stable interface,
  even though the functions that run it are.
- **The generated GraphQL schema module itself**, as distinct from the schema it
  produces.
- **Seeds, fixtures, `projects/example/` and `test/support/`.** The example overlay is a
  worked reference that tracks the core; it is not an API. Nor is core test
  support: `test/support/` compiles only in the core's own `:test` env, and
  nothing in it — `KilnCMS.FixturePlugin` included — is a name your overlay
  may hold.

  One in-tree exception, which is **not** a pattern to copy.
  `projects/example/project.exs` restates `KilnCMS.FixturePlugin` in its
  `:test` plugin list. That is not the example depending on a fixture; it is
  the replace semantics of `:plugins`. `config/test.exs` registers the fixture
  plugin, `config/project.exs` is imported last, and an Elixir config list is
  *replaced* rather than merged — so activating the example inside this
  repository without restating it would deregister the plugin the core's own
  suite is written against. The example lives in the core's repo and is
  compiled by the core's `:test` env; your overlay is not, and has its own
  test suite. What does transfer is the mechanic: `:plugins` replaces, exactly
  as `:ash_domains` and `:content_domains` do, so every core entry you want
  kept has to be restated — and re-synced when you bump the pin. A core module that becomes a domain
  (`KilnCMS.Backups`, #2217; `KilnCMS.Security`, #2241) must be added to your
  list on that bump, or `mix ash.codegen` offers to drop its table.
- **`to_markdown/1` on a block module.** `KilnCMS.Blocks.to_markdown/1` calls
  it for the `llm` fired surface when a block module exports it, and falls
  back to the block's `search_text/1` otherwise. It is probed with
  `function_exported?/3`, not declared on `Kiln.Block.Renderer`, and nothing
  tests an overlay block's implementation of it. Your block may define it, and
  the `llm` surface will use it today; a minor may rename or replace the probe.
- **A hand-rolled `@behaviour`, when a callback is added.** The `use` form
  inherits a default for every callback, so an addition is invisible to it. A
  module that declares `@behaviour Kiln.Plugin` (or any behaviour above) itself
  gets a missing-callback warning instead, which `--warnings-as-errors` turns
  into a failed build. `Kiln.Plugin` declares no optional callbacks at all, and
  `Kiln.FieldType` marks only its late additions optional. Hand-rolling is
  allowed (`mix kiln.plugins.doctor` accepts it); it is not protected against
  additions.
- **Every other `mix kiln.*` task** — the operator tasks (backfills,
  re-encryption, exports, imports, re-firing) and the developer ones — and the
  code `mix kiln.gen.content` and `mix kiln.gen.plugin` write, which is a
  starting point you own once it is generated. A release that needs you to run
  a task names it, spelled as it is in that release, in its upgrade notes.

## What a minor may still do to you

Four things a minor is allowed to do that can still cost you work. None of
them breaks compilation, which is why none of them is a major.

**It may add migrations, including to the tables your content types project.**
The `KilnCMS.CMS.Content` macro contributes attributes to *your* resources, so
a core migration that adds a column adds it to every overlay table too — and
your tree carries its own migrations and snapshots, which the core's codegen
cannot see. This has taken production down twice: a `seo_keywords` column
(#452, fixed by #459) and a `path_alias` column (#488, fixed by #504), each
time as `undefined_column` on the first request to a content API. The core's
own `overlay_drift` CI job exists to catch exactly this against the in-tree
example. **Run its equivalent in your repo** — see below.

1.16 is an instance: the versions mixin every content type's `*_versions`
table gets now declares an index on `user_id`, built concurrently (#2526).
`mix ash.codegen --check` reports drift on each of your `*_versions` tables
until you run `mix ash.codegen <name>` in your overlay and ship the migration
it writes; the in-tree example's is
`projects/example/priv/repo/migrations/20261214221358_erasure_account_ref_indexes_overlay.exs`.

**It may add a callback to a behaviour.** With `use Kiln.Plugin` you inherit a
default for every callback, so an addition is invisible to you. A module that
hand-rolls `@behaviour Kiln.Plugin` instead gets a missing-callback warning,
which is an error under `--warnings-as-errors`. Use the `use` form; it is the
documented path, and it is what keeps additions non-breaking.

**It may change what a new install defaults to.** Defaults are not data
migrations: an existing deployment keeps its stored settings. Where a default
changes in a way an operator should know about, the release carries an
`### Upgrading` note, and `mix kiln.update` prints it before moving your pin.

**It may refuse input a documented write used to accept,** when accepting it
broke reads, corrupted content or let a change skip review. The release lists
it under Breaking with the request before and after; renames and reshaped
responses still need a major. See
[ADR 0084](decisions/0084-a-minor-release-may-tighten-a-documented-write-when-the-old-input-corrupted-data-or-bypassed-review.md).

**One security exception changes an answer.** The provenance endpoints no longer
sign a manifest on request: content with no stored manifest answers `404`, and
`…/verify` judges the stored one. It covers those two answers only. See
[ADR 0124](decisions/0124-the-manifest-endpoint-answers-not-found-for-content-with-no-stored-manifest-and-that-ships-without-a-major-release.md).

## When a covered surface must change

Additive first, always: a new option, a new optional callback, a new function
beside the old one. Where that is impossible:

1. **Keep the old surface working for at least one minor**, with the
   replacement documented beside it and a `### Deprecated` entry naming both
   and the major that removes it.
2. **Mark it deprecated** where the compiler can carry the marker, so the
   warning reaches you at build time rather than in a changelog you skimmed:
   `@deprecated` on a function, a compile-time warning at your own `use` line
   for a macro option. Where the compiler cannot see the surface — a route, a
   stored row, a job already in the queue — the core logs a warning each time
   it is used (`KilnCMS.Deprecations`), and `mix kiln.deprecations` lists the
   data that still depends on it.
3. **Remove it only in a major**, with an `### Upgrade notes` section that
   names the mechanical edit — what to rename, to what, and in which files.

A name is never silently repurposed. Reusing an existing option or callback
name for different behaviour is the one change that defeats every check here,
because it compiles.

## Deprecated surfaces

The policy above was first used in 0.12 ([#1537](https://github.com/The-Verscienta/kiln_cms/issues/1537),
[#1538](https://github.com/The-Verscienta/kiln_cms/issues/1538)), and 1.0
removed what 0.12 deprecated
([#1543](https://github.com/The-Verscienta/kiln_cms/issues/1543)).

### Removed at 1.0

| Removed | What happens now | Instead |
|---|---|---|
| `published?:` on `use KilnCMS.CMS.Content` | the generic unknown-option warning at your `use` line (a compile error from 2.0) | remove it; every content type has the `:published` read |
| `/editor/pages/:id` and `/editor/posts/:id` as editor routes | a `301` to the new route, for old bookmarks and mail. The redirect is a courtesy, not a covered surface | `/editor/content/page/:id` and `/editor/content/post/:id` |
| The `User.audiences` fallback for an account with no organization membership | such an account reads no gated content until it holds a membership. After every deploy a background job gives it one on the default organization, carrying its audiences (`KilnCMS.Accounts.LegacyAudiencesWorker`) | an `OrgMembership` carrying the audiences. Run `mix kiln.deprecations --migrate-audiences` on 0.12 before upgrading, so there is no moment without access |
| Webhook and newsletter jobs enqueued without `org_id`, and the pre-ledger webhook job shape | cancelled when they run, with an error in the log; their work is not done | nothing to change in code; let the queue drain on 0.12 before upgrading. `mix kiln.deprecations` counts what is left |

`User.audiences` itself is kept: no access decision reads it, but it is the
only record of what a legacy account held, and billing still writes the
cross-organization union there. 2.0 may drop the column.

### Still deprecated

| Deprecated | How you are told | Instead |
|---|---|---|
| The legacy block bridge — **removed at 1.0**: `TypedBlocks.to_legacy/1`, `from_legacy/1`, `KilnCMS.CMS.Block` and the legacy `type`/`content`/`data` write shape, which a write now refuses with a cast error. Stored rows in that shape are still read. `RichText.legacy_html` is **kept**, deprecated, as the fallback for HTML Portable Text cannot hold faithfully | a compile error for the functions and the module; a cast error for the write shape; `deprecated` in the block JSON Schema | `to_typed/1` in place of `from_legacy/1`; render from typed blocks; write the typed shape (`%{"_type" => "heading", "text" => …}`) |
| The default of `CHALLENGE_API_SIGN_IN` (off) on a deployment with a usable human-verification provider (1.17.0). The next major release, 2.0.0, and no earlier than 2027-06-17, challenges `POST /api/auth/sign_in` by default there: an unset value changes meaning, so it waits for a major; the variable and the endpoint keep their names and `true` and `false` keep their meaning | a boot warning while it is unset; the **Human verification** posture check says **Review** | set `CHALLENGE_API_SIGN_IN=true` or `false` explicitly ([For API clients](human-verification.md#for-api-clients)) |

`mix kiln.deprecations` (in a release,
`bin/kiln_cms eval 'KilnCMS.Release.deprecations()'`) exits non-zero while
this instance still holds data that only a removed surface read — accounts on
the audiences fallback, or jobs in a pre-0.12 shape — so it can gate an
upgrade to 1.0.

## Protecting your overlay in CI

Four checks, but they do not all run in the same place — two need more than a
source tree, which is the detail that makes people skip them.

**On every build**, with your `config/project.exs` in place and your overlay's
`priv/` merged, exactly as the image build does it:

```bash
mix ash.codegen --check     # the core's overlay_drift job, run against you
mix kiln.plugins.doctor     # domains registered, no name collisions
```

Without the activation step the first one checks the core alone: it passes
while your tables drift, which is the failure it exists to catch.

**Against a migrated database** — post-deploy, or in a job with Postgres, as
it inspects the live schema rather than your source:

```bash
mix kiln.search.check       # every content type has its search-vector migration
```

**From inside your pinned Kiln checkout**, not your overlay repo — the task
refuses to run anywhere else, and it fetches from the network unless you pass
`--no-fetch`:

```bash
mix kiln.update --check --exit-code
```

Pin to tags rather than a branch. `mix kiln.update --ref main` deliberately
skips both the version comparison and the upgrade notes, so tracking `main`
means opting out of every guarantee on this page.

## Known soft spots

Stated rather than discovered later.

- **The block upcast path has run once, on one step.** `heading` is at
  version 2, and `mix kiln.blocks.backfill` (#1537) rewrites stored blocks
  through the same `migrate` chain the lazy read uses — tested against a
  corpus of every stored shape (`test/support/legacy_block_corpus.ex`), not
  yet against a large production archive. A missing `migrate` step is a
  compile warning (`Kiln.Block.MigrationChain`; an error from Kiln 2.0), and a
  stored block behind the gap is refused — left as stored, `_version`
  included — rather than stamped current; `KilnCMS.Blocks.Upcaster.try_upcast/2`
  says why. If your overlay versions a block, add the stored shapes it
  replaces to a corpus like that one, and run the backfill with `--dry-run`
  first.
- **Upcasting is lazy until you run the backfill.** Stored blocks behind the
  head version are upcast on every read, and rewritten on disk only by
  `mix kiln.blocks.backfill`, which you run — nothing schedules it. Either way,
  already-fired artifacts need re-firing (`mix kiln.refire_all`) after a
  block's shape changes.
- **Rows written before the typed block storage are converted on read until
  the backfill has run.** The tolerant read stays after 1.0 — for the rows the
  backfill reports rather than rewrites, and for version history, which is
  hash-chained and keeps being read in whatever shape it was written. A block
  of a type this build no longer has, or an element that is not a block, reads
  as a `custom` block carrying its payload, so delivery never fails on it. Only
  the legacy *write* shape was removed at 1.0 (#1543).
- **`to_markdown/1` on a block module is probed informally**, not declared on
  the renderer behaviour. Treat it as unstable until it is.
- **The hand-rolled `@behaviour` path is fragile against additions, on every
  behaviour here.** `Kiln.Plugin` declares no optional callbacks at all, and
  `Kiln.FieldType` marks only its late additions optional (`input_parts/1`,
  `tokens/1`, `json_schema/1`, `graphql_kind/1`, `description/0`,
  `input_hook/1`, `handle_input_event/3`, `widgets/1`, `multiple?/0`,
  `unique_items?/0`) — the rest are
  required-but-defaulted, exactly like `Kiln.Plugin`'s. So a module that
  declares `@behaviour` instead of using the `use` form gets missing-callback
  warnings when a callback is added, which `--warnings-as-errors` turns into a
  failed build. The `use` form is what makes additions safe; prefer it.
- **An update action you add to a content resource refuses a trashed row,
  unless you opt it out at the action.**
  `use KilnCMS.CMS.Content` registers `KilnCMS.CMS.Changes.RefuseTrashed` on
  every update action (#2332), yours included, so a write to a record in the
  trash fails with `Ash.Error.Changes.StaleRecord`. Core's own exemptions are
  `KilnCMS.CMS.Changes.RefuseTrashed.exempt_actions/0` (`:restore`,
  `:clear_reference_target`, `:convert_custom_field`, `:resnapshot_media`)
  ([ADR 0052](decisions/0052-a-trashed-content-row-refuses-every-update-by-default-through-a-row-filter.md)).
  The last two mean `mix kiln.fields.convert` and `mix kiln.media.resnapshot`
  also write your content types' trashed records (#2533).

  If your action is routed over JSON:API or GraphQL, or is an MCP tool, and
  filters on the row (a state, `optimistic_lock`), a request that loses a race to another write
  answers not-found, though the record is still there. Declare
  `change KilnCMS.CMS.Changes.ReportWriteConflict` first in the action, right
  after `KilnCMS.CMS.Changes.CheckExpectedVersion` if it has that, and the
  answer is a `409` / `conflict`, as on core's own actions (#4030), and over MCP
  a tool error that says to read the record again (#4070). A trashed
  record stays not-found, and other callers still get the `StaleRecord`.
  The change takes every miss of the filter for a race, so an action that
  filters on a state must also refuse a record that was in another state when
  it was read, as `transition_state` does. Otherwise a client is told to retry
  a write that can never succeed.

  If your action manages a relationship from an argument, also give it
  `change optimistic_lock(:lock_version)`, as core's do, or
  `KilnCMS.CMS.Changes.TouchOnManagedArguments`. Without one of them, a
  JSON:API or GraphQL write that changes only the relationship changes no
  column, Ash skips the `UPDATE` and the trash check with it, and the
  relationship of a record trashed mid-request is still written (#3900).

  An action of your own that must write trashed rows on purpose, such as a
  maintenance pass that has to reach the trash or a restored record would
  come back stale, carries `KilnCMS.CMS.Changes.AllowTrashedWrites` in its own
  `change` list, with the reason (#2530):

  ```elixir
  defmodule MyApp.Catalog.Product do
    use KilnCMS.CMS.Content, type: :product, domain: MyApp.Catalog

    actions do
      update :retag do
        require_atomic? false
        accept [:seo_keywords]

        change {KilnCMS.CMS.Changes.AllowTrashedWrites,
                reason: "the keyword sweep covers trashed products too"}

        change KilnCMS.CMS.Changes.UnchangedSinceRead
        change KilnCMS.CMS.Changes.SetSearchText
        change KilnCMS.CMS.Changes.KeepUpdatedAt
        change {KilnCMS.CMS.Changes.FireArtifacts, only_when: :published, skip_trashed: true}
      end
    end
  end
  ```

  `Example.Catalog.Product.:retag` in `projects/example` is the worked
  example. What the marker does and does not do:

  - `:reason` is required. A marker without one, or with a blank one, is a
    compile-time warning, so a `--warnings-as-errors` build fails on it.
  - Only an update action's own `change` list is read. A marker in the
    resource's `changes` block, or on a create or destroy action, exempts
    nothing and is also a compile-time warning. So is a marker with a
    `where:`: the exemption is for the whole action, never for some rows. Nothing a caller passes
    (context, arguments) can switch the guard off.
  - The action then takes live and trashed rows alike, including from a
    struct loaded before someone trashed or restored the record. What it
    does to either is up to you, and the example above is shaped like core's
    backfills for that reason. Most rows a sweep touches are live, so keep
    their derived state in step (`SetSearchText` when you write a searched
    field) and lose to an editor's save rather than overwrite it
    (`UnchangedSinceRead`). A trashed row's artifacts were purged when it was
    trashed, so fire with `{KilnCMS.CMS.Changes.FireArtifacts, skip_trashed: true}`,
    which judges the row the `UPDATE` returned. Don't send a webhook for a
    trashed row; `KeepUpdatedAt` stops the sweep from bumping `updated_at`.
  - Your other update actions, and the ones the macro generates, still
    refuse a trashed row. `KilnCMS.CMS.Changes.RefuseTrashed.exempt_actions/1`
    lists every exempt update action of a resource, core's and yours, and
    `RefuseTrashed.exempt?/1` answers for one action. Core's four exemptions
    go by action name; the macro defines those actions, so an overlay cannot
    declare its own action under one of those names.

## Status of this document

From 1.0.0 this page is the definition of what a major bump means — and the
reason a major is rare rather than routine. Removing a covered surface, or
changing what one means, takes a major release and goes through the
deprecation path above; adding one does not.
