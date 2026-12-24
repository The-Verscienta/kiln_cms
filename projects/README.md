# projects/ — downstream project overlays

KilnCMS is a reusable core: nothing project-specific is committed here. A
deployment layers its own subproject onto this directory **at image-build
time** and activates it via config — the core repo never changes.

## The overlay contract

This section describes how an overlay *attaches*. For what it may rely on
across releases — which surfaces a major bump covers, which may change in a
minor, and the deprecation path when a covered one has to go — see
[The overlay contract](../docs/overlay-contract.md).

A subproject is a `projects/<name>/` directory (this path is in
`elixirc_paths` for every env — see `mix.exs`) containing:

- an **Ash domain** (e.g. `MyProject.Catalog`) whose resources are built on
  `KilnCMS.CMS.Content` with `domain: MyProject.Catalog` — admin CRUD,
  delivery APIs, search, webhooks and workers follow automatically once the
  domain is registered;
- a **`Kiln.Plugin`** module declaring the domain (verified by
  `mix kiln.plugins.doctor`), plus any blocks/nav/routes/children it adds,
  and, when the domain has tables other than content types, a
  `staging_scrub/0` entry for each, or the staging scrub refuses to run
  ([Staging scrub](../docs/plugin-extensibility.md#staging-scrub));
- optionally mix tasks, importers, fixtures and tests.

Activation is config-only. `config/config.exs` ends by importing
`config/project.exs` **when present** (a clean core checkout has none — the
file is git-ignored here). The overlay ships one that registers everything:

```elixir
import Config

config :kiln_cms,
  ash_domains: [KilnCMS.Accounts, KilnCMS.CMS, ..., MyProject.Catalog],
  content_domains: [KilnCMS.CMS, MyProject.Catalog]

config :kiln_cms, :plugins, [MyProject.Plugin]
```

`:content_domains` is read at compile time by the GraphQL schema and the
JSON:API router, so registering a domain there exposes its types on every
delivery surface with no core edits.

### Dependency plugins: `config/project_deps.exs`

A plugin that ships as a Mix dependency (Hex, `git:` or `path:`, built on
`kiln_plugin`) is installed the same config-only way (#1967). The overlay
ships `config/project_deps.exs`, a list of dependencies written as in a
`mix.exs` deps list, and the core's `mix.exs` appends it to its own:

```elixir
# config/project_deps.exs
[
  {:kiln_ratings, "~> 1.0"},
  {:kiln_cloudflare_images, github: "The-Verscienta/kiln_cloudflare_images", tag: "v0.1.0"}
]
```

While that file exists, Mix locks into `config/project.lock` instead of the
core's `mix.lock`. The first `mix deps.get` seeds it from `mix.lock`, so the
core's own dependencies stay at the versions the release was tested with, and
adds the overlay's entries. Both files are git-ignored in the core, so the pin
never looks patched, and the overlay commits both: `project.lock` is its
reproducibility record. The rules:

- an entry may not set `override: true`, which would silently replace a
  version the release was tested with. A real conflict fails where Mix reports
  a diverged dependency;
- `only:` works as in mix.exs, for an overlay's dev or test helpers;
- a `path:` is relative to the core checkout;
- `mix kiln.plugins.doctor` fails if a core dependency moved inside
  `project.lock`, and notes a plugin installed here but missing from
  `config :kiln_cms, :plugins`.

## Building an overlaid image

The downstream repo pins this repo (submodule or fetched ref) and its
Dockerfile copies the core plus its overlay:

```dockerfile
COPY upstream/ ...                     # this repo, pinned
COPY projects  projects                # the subproject
COPY config/project.exs config/        # activation config
COPY config/project_deps.exs config/project.lock config/   # its dependencies, if any
```

The core's own Dockerfile copies `config/project_deps.exs` and
`config/project.lock` before `mix deps.get` when the build context has them.
A downstream Dockerfile that runs `mix deps.get` itself has to copy them (and
`config/project_deps_hook.exs`, which `mix.exs` requires) before that step.

The build holds to the lock it is given (`mix deps.get --check-locked`) and
fails with "Your mix.lock is out of date" when `config/project.lock` doesn't
match your dependencies: run `mix deps.get` in the core checkout and commit the
lock. Only a build with a `project_deps.exs` and no `project.lock` resolves
versions as it goes.

## Staying up to date

Updating Kiln means moving the pin to a newer upstream release, rebuilding, and
redeploying. Run it **from inside the pinned Kiln checkout** — whichever path
your layout uses (`kiln/upstream`, `upstream/`, …), submodule or fetched ref:

```bash
cd <your kiln checkout>
mix kiln.update --check     # what's new, new migrations, upgrade notes
mix kiln.update             # move the pin to the newest release
```

It refuses to run anywhere else: it identifies the repo to move from the
directory it runs in, so from the project repo it would read *your* tags,
migrations and changelog as Kiln's. It targets tagged releases, refuses to move
a dirty or locally-patched pin, and refuses a major jump (which by this repo's
versioning means *your subproject needs code changes*) without `--allow-major`.
It never runs migrations or deploys — it prints those steps, in the order you
run them. With a `config/project_deps.exs`, it re-seeds `config/project.lock`
after moving the pin: the new release's versions for every core dependency,
the overlay's own entries carried over. Commit the re-seeded lock in the
overlay after the `mix deps.get` it prints.

A deployed instance also reports its version and whether it's behind at
`/editor/system`, and prints the same command. The image cannot know where your
pin lives; set `KILN_PIN_PATH` (e.g. `kiln/upstream`) if you want that page to
show the matching `cd` too.

Full release and upgrade process: [`docs/releasing.md`](../docs/releasing.md).

## Reference

The first real subproject — Verscienta Health (`Verscienta.Catalog`, six
content types, a two-pass Directus ETL importer) — lives in the
[verscienta-base](https://github.com/The-Verscienta/verscienta-base) repo
under `kiln/`, and was extracted from this repo where it originally landed
(#236).

Two subprojects are committed in-tree. `example/` (`Example.Catalog`) is a
deliberately subject-agnostic showcase for a fictional generic company
("Acme"), built to demonstrate as much of kiln_cms's own capability surface
as it can (custom fields, a plugin-contributed block and field type, a
no-code dynamic content type, events, multi-locale content, audience
gating, and seeded automation/webhook/experiment/release examples — see its
README). It follows the same contract: the domain compiles but stays
**dormant** — core config never registers it, its migrations and snapshots
live under `example/priv/` (not the core `priv/`), and
`Kiln.CoreAgnosticTest` enforces that no unregistered project's schema leaks
into a core build. Activation is still deploy-side via `config/project.exs`.

`rankscore/` (`Rankscore.Imports`) imports articles generated by RankScore as
posts. It is dormant in the same way, with its migration under
`rankscore/priv/`; its README covers setup.
