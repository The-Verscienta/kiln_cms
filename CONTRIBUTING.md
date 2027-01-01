# Contributing to KilnCMS

Thanks for contributing! This guide covers the development workflow and the
conventions that keep the codebase consistent. For the project vision and
architecture see [`KilnCMS_Project_Plan.md`](KilnCMS_Project_Plan.md); for the
authoritative, always-in-context coding rules see [`AGENTS.md`](https://github.com/The-Verscienta/kiln_cms/blob/main/AGENTS.md)
(which also links the per-package Ash/Phoenix usage rules).

By participating you agree to the
[Code of Conduct](https://github.com/The-Verscienta/kiln_cms/blob/main/.github/CODE_OF_CONDUCT.md).
Found a security problem? **Don't open an issue** — follow the
[security policy](https://github.com/The-Verscienta/kiln_cms/blob/main/.github/SECURITY.md)
and report it privately. Have a fix for it too? Offer it in the private
advisory, not in a pull request: a public fix shows everyone the flaw before
there is a release to install.

## Getting set up

See the **Getting started** section of the
[README](https://github.com/The-Verscienta/kiln_cms/blob/main/README.md)
for the full setup (`docker compose up -d postgres`, then `mix setup`). A few
environment notes that bite people:

- **`mix` must be on your `PATH`** (Homebrew installs to `/opt/homebrew/bin`).
- **First run fetches 102 MB, not 773 MB.** The ML stack behind semantic
  search (Bumblebee, Nx, and EXLA — 671 MB of `deps/`, plus a one-time 110 MB
  XLA archive download) is **opt-in**, because semantic search itself ships
  disabled. `mix setup` prints one line saying it was skipped. Working on that
  feature? Export `KILN_ML=1` and re-run `mix deps.get && mix compile`, and keep
  it exported for every `mix` invocation after that — including `mix test` and
  `mix precommit`, which skips `deps.unlock --unused` without it (that command
  would otherwise strip the opted-out deps out of `mix.lock`). CI's
  `Optional ML stack (semantic search)` job is the leg that compiles and tests
  that shape.
- **Clone to a path without a space.** One dependency cannot compile under
  such a path: `picosat_elixir`, Ash's policy SAT solver. Its Makefile uses
  absolute paths as make targets, and make splits them at the space. The
  resulting error says to install gcc and make, but they are not the cause.
  `mix setup` stops before `deps.get` if the path has a space. The upstream fix,
  [bitwalker/picosat_elixir#14](https://github.com/bitwalker/picosat_elixir/pull/14),
  is not released yet. Every other native dependency builds under a spaced
  path. iCloud Drive's folder (`~/Library/Mobile Documents/…`) fails only
  because its name has a space.
- **OTP 29.1.1's `:httpc` header limit is lifted for Mix only.** inets 9.8
  caps response headers at 10240 bytes, which GitHub's release redirects have
  exceeded, so tailwind and the precompiled NIFs of y_ex, lazy_html and vix
  failed to download with `{:header_too_long, {:max, 10240}}`. `mix setup`,
  `mix assets.setup` and `mix deps.compile` build a patched `httpc` from
  `rel/docker/httpc_header_limit.escript` into `_build/httpc_patch/` and load
  it into that Mix VM only; your OTP install is never written to. A plain
  `mix compile` or `mix tailwind.install` on a fresh tree does not get it, so
  run `mix setup` (or `mix deps.compile`) first.
- **`igniter` is a real dependency.** `mix kiln.gen.content` and
  `mix kiln.gen.plugin` are Igniter tasks. Removing it does not crash the
  compiler; it removes those two generators.
- **Node.js is required for assets** — the editor bundles JS deps (TipTap) that
  esbuild pulls from `assets/node_modules`. `mix setup` runs `npm install` for
  you; otherwise run `npm install` in `assets/`. `assets/node_modules` is
  gitignored; `assets/package-lock.json` is committed.

`mix setup` seeds a demo admin (`admin@kiln.test` / `kilnadmin123`) and editor
(`editor@kiln.test` / `kilneditor123`); override with the `ADMIN_*` / `EDITOR_*`
env vars. Sign in at `/sign-in`, or use AshAdmin at `/admin` (dev only).

In dev, AshAdmin uses your signed-in user as its actor automatically, so admin
actions run under real RBAC policies — sign in as the editor and you'll only see
what an editor is allowed to do. You can still impersonate a specific record by
picking an actor from the AshAdmin toolbar (that choice overrides the default).
This wiring lives in `KilnCMSWeb.AshAdmin.ActorPlug` and is enabled only when
`dev_routes` is on (`config :ash_admin, :actor_plug, ...` in `config/dev.exs`).

## Development workflow

### Modeling is done in Ash — never hand-write migrations

KilnCMS models its domain with Ash resources. To change the schema:

1. Edit the resource (e.g. `lib/kiln_cms/cms/page.ex`).
2. Generate the migration **and** resource snapshot:
   ```bash
   mix ash.codegen <descriptive_name>
   ```
3. Apply it:
   ```bash
   mix ash.migrate
   ```

Commit the generated migration **and** snapshot together with the resource
change. Don't hand-edit files under `priv/repo/migrations/` or
`priv/resource_snapshots/` — they're generated and checked.

CI runs `mix ash.codegen --check`, which fails the build if the committed
migrations/snapshots don't match the resources (i.e. you edited a resource but
forgot to run `mix ash.codegen`). Run the same check locally before pushing:

```bash
mix ash.codegen --check   # exits non-zero when codegen is pending
```

### Every action gets a domain code interface

Call into resources through the domain code interfaces (`CMS.create_page!`,
`CMS.list_pages!`, `Accounts.get_user_by_email`, …) — **not** raw
`Ash.create!/read!` — in app code, seeds, and tests. When you add an action,
add a matching `define :name, action: :name` on the domain. Ash also generates
`can_*?/2` helpers (e.g. `CMS.can_publish_page?(actor, page)`) — use them for
authorization-driven UI.

### Authorization is mandatory

Every domain/content resource uses `Ash.Policy.Authorizer`. The role model
(`User.role` → `:admin` / `:editor` / `:viewer`):

- **published** content is world-readable (headless delivery); **unpublished**
  is editor-only,
- create/update + workflow transitions require **editor** (or admin),
- hard deletes are **admin-only**, admins bypass.

A new resource without policies is a bug. Pass the current user as `actor:` to
code-interface calls so policies can evaluate.

## Quality gate

Run this before every PR — it's the same gate CI enforces:

```bash
mix precommit
```

It runs: `compile --warnings-as-errors`, `deps.unlock --unused`, `format`,
`credo --strict`, `sobelow` (security scan), `deps.audit` and `hex.audit`
(dependency CVE scans, see below), `kiln.plugins.doctor`, and the test suite. CI
([`.github/workflows/ci.yml`](.github/workflows/ci.yml)) additionally runs
`mix ash.codegen --check` (migration/snapshot drift, see above),
`mix dialyzer` (the first local run builds a PLT and is slow; it's cached
afterwards), and a **gettext catalog gate** — `mix gettext.extract --merge`
must leave `priv/gettext` unchanged. That gate is CI-only and is not part of
`mix precommit`, so run it yourself before pushing any change that adds,
removes or rewords a `gettext(...)` string:

```bash
mix gettext.extract --merge && git diff --exit-code -- priv/gettext
```

Merely *moving* code no longer drifts the catalogs. `mix.exs` sets
`gettext: [write_reference_line_numbers: false, sort_by_msgid: :case_sensitive]`
for exactly that reason: reference comments keep the file name but not the line
number, and entries are sorted by msgid rather than by wherever the extractor
happened to find them.

Before that, a five-line shift in a large LiveView rewrote ~3,300 catalog lines
and re-conflicted every other open PR — which made merging strictly serial and
cost several branches three rebases each.

So if your diff touches no `gettext(...)` string, expect `priv/gettext` to come
back clean, and treat churn there as a signal that something really did change.

### Documentation

CI builds the docs with `mix docs --warnings-as-errors` in its own job. Like the
gettext gate this is CI-only, so run it yourself if you renamed a file under
`docs/`, changed a link between guides, or wrote a moduledoc that references
another module or function:

```bash
mix docs --warnings-as-errors
```

It fails on dead cross-references — a `docs/` file listed in `extras` that no
longer exists, a `` `Module.fun/2` `` that was renamed or changed arity. Adding
a new guide means adding it to both `extras` and `groups_for_extras` in
`mix.exs`; an unlisted guide is silently invisible in the generated sidebar.

The group also decides whether the guide is published to kilncms.dev's `/docs`,
which `scripts/publish_docs.exs` builds from the same two lists. Each group is
classified in `scripts/publish/docs.exs` as public (a section of the index),
contributing (the last section, **Contributing to Kiln**, for pages about
working on Kiln rather than using it) or internal (plans, audits and records,
never published). A new group has to be added to one of those three lists, or
the publisher raises; `test/scripts/publish_docs_test.exs` and CI's publisher
dry run catch it on the pull request. If the guide is one an editor, a
developer or an operator should read first, add it to that role's list in
[Reading paths by role](docs/reading-paths.md), the one place the role tracks
are curated; the index inlines them. Each track holds four to eight guides,
each a published guide linked once, and the same test enforces that, so a
full track means swapping a guide out rather than adding one.

Every published guide is filed under the site's **Documentation** category
(slug `documentation`), and the index's **Search the docs** link is
`/search?category=documentation`, which searches the guides and nothing else
(#2457). The category is a site setup step: create it once at
`/editor/taxonomy`, or the publisher raises before publishing anything. The
publisher writes it on every guide it publishes, so it **overwrites any
category an editor sets on a Doc entry on the site**; to change how the guides
are scoped, change `@category_slug` in `scripts/publish/docs.exs`, not the
entries.

"View Source" links resolve against the release tag matching `mix.exs`'s
version, so in a local build they point at the last release rather than at your
branch. That only matters if you are checking the links themselves; pin them to
what you built with `DOCS_SOURCE_REF=$(git rev-parse HEAD) mix docs`.

**A link to a `README.md` is written as a full URL.** ExDoc resolves a relative
link between guides by **basename alone** — it ignores the directories you wrote
and takes whichever extra with that basename was registered last in `mix.exs`.
Four extras are called `README.md` (the root one plus `examples/`, `projects/`
and `clients/elixir/kiln_client/`), so `[Overview](../README.md)` rendered as a
link to the Elixir client's page, and `mix docs --warnings-as-errors` reported
nothing: it warns only when a basename is missing entirely, never when it
resolves to the wrong page. Link any README by its full
`https://github.com/The-Verscienta/kiln_cms/blob/main/…` URL, which is right both
on github.com and in the generated docs — the same reason `.github/SECURITY.md`
and `AGENTS.md` are linked that way. A test
(`test/kiln_cms/docs/extras_links_test.exs`) fails the build if any relative link
between extras renders as a link to a different file than the one it names; the
fix is the full URL, never reordering `extras:`, which only moves which of the
colliding links is wrong.

**Link a source file relatively** (from a guide in `docs/`,
`[search.ex](../lib/kiln_cms/search.ex#L56)`):
GitHub resolves it at the tag or branch being viewed and the kilncms.dev
publisher rewrites it to `blob/main`, and the same test fails when the file it
names does not exist (the `extras/0` comment in `mix.exs` has the details).

**A `#fragment` link must land in both renderings.** ExDoc and github.com
slug headings differently: GitHub keeps a hyphen for each space around dropped
punctuation (`## Storage & CDN` → `storage--cdn`) where ExDoc collapses the run
(`storage-cdn`), an apostrophe or slash splits the word in ExDoc and not on
GitHub (`What's` → `what-s` vs `whats`), and ExDoc gives ids only to `##` and
`###` headings. `--warnings-as-errors` never looks at fragments. The same test
fails when a fragment between extras is missing from either slug set. Fix it by
linking the file without a fragment and naming the section in the sentence
("see *Storage & CDN* in …"), or — once you have checked that nothing outside
the docs uses the old anchor — by rewording the heading so both slugs agree
(`## Storage and CDN`).

**Plans and spikes carry a `Status:` line.** Consult the [planning index](docs/planning-index.md)
and [priority rubric](ROADMAP.md) before starting work. Every plan in
`docs/plans/`, top-level roadmap, `docs/*-plan.md` and `docs/*-spike.md`
states its status in its first lines — `Status: shipped`,
`Status: design only`, `Status: historical snapshot (date)` — and a test
(`test/kiln_cms/docs/status_header_test.exs`) fails the build when one is missing. If the
document also has a phase table, the header summarizes the table and changes in
the same commit as it. A header that says "design only" above a table of
"done" rows is the drift this rule exists to stop.

**A screenshot in a guide is a WebP file under `docs/images/<guide>/`.** Link it
relative to `docs/` (`![alt](images/editorial-workflow/2-draft.webp)`), on a
paragraph of its own, with alt text that describes the whole screen. That one
path works on GitHub, in ExDoc (which copies `docs/images/` as `images/`), and
on kilncms.dev, where the publisher uploads the file to the media library and
publishes it as an image block. Captions are not shown on kilncms.dev, so put
what the reader should notice in the text under the image. How to capture,
annotate and size one is under *Browser E2E (Playwright)* below, in
"Adding screenshots to a guide".

`docs/` is the published guide tree. Agent work-plans and scratch specs don't
belong in it; the PR description is where a finished plan lives.

### Dependency audit

`mix deps.audit` ([mix_audit](https://github.com/mirego/mix_audit)) checks
`mix.lock` against mirego's mirror of the Elixir security advisory database;
`mix hex.audit` checks it against the advisories Hex itself serves. Both run in
`mix precommit` and in the `Dependency audit` CI job, because the two databases
drift: on 2026-09-18 the mirror carried none of the 89 advisories (six
CRITICAL, all in `ash_authentication`) that Hex listed against the v0.9.0 lock.

The CI job covers every `mix.lock` in the repository, and every
`package-lock.json` with `npm audit` (high and critical advisories, dev
dependencies included). It also runs every night, and keeps an open issue while
it fails. It never blocks a merge, but a release image isn't published while
the audit of what ships in it fails. To run the whole of it locally:

```bash
scripts/ci/audit_dependencies.sh --all
```

Because the advisory database moves independently of this repo, **this check can
fail on a PR that touched no dependencies** — that means a new advisory landed
against something already locked, not that your change broke anything. It has
its own job precisely so that failure doesn't bury the lint/test results of an
unrelated change. Remediate by upgrading the affected dependency; if no fixed
version exists, document the accepted risk and acknowledge the advisory
(mix_audit's ignore options; the `:hex` section of `mix.exs` for `hex.audit`)
rather than dropping the check.

The job fetches the advisory database explicitly before running the audit.
mix_audit clones it at run time and ignores the exit status of its own git
commands, so a failed fetch would otherwise leave it with zero advisories and a
green "No vulnerabilities found" — a pass that verified nothing.

### Testing

- Use `KilnCMS.DataCase` for data-layer tests (SQL sandbox).
- Test domain behaviour **through the code interfaces**; test authorization
  with the generated `can_*?` helpers or `Ash.can?`.
- Use globally unique values for identity fields
  (`"...-#{System.unique_integer([:positive])}@example.com"`) to avoid
  concurrent-test deadlocks.
- Seed fixtures with `Ash.Seed.seed!` when you want to bypass the very
  policies/actions under test.
- Muted text must be `text-base-content/70` or darker; a lexical guard
  (`test/kiln_cms_web/muted_text_contrast_test.exs`) fails on lower values in
  public paths and ratchets the console. After lowering a console count,
  regenerate its baseline with
  `KILN_UPDATE_CONTRAST_BASELINE=1 mix test test/kiln_cms_web/muted_text_contrast_test.exs`.
  See [Muted text](docs/design-language.md#muted-text).

### Run the suite in parallel locally

Use `mix kiln.test.fast` for a full local run with the same default exclusions
as `mix test`. It runs separate Elixir processes so even serial modules in
different partitions can run concurrently. Each worker gets its own numbered
Postgres database (`kiln_cms_test1`, etc.), temporary directory, upload roots
and failure manifest. Leave `MIX_TEST_PARTITION` unset and run one matrix at a
time per database server. The first run sets up the databases.

```sh
mix kiln.test.fast --partitions 4 --seed 123
mix kiln.test.fast --partitions 4 --seed 123 --cover
mix kiln.test.fast --partitions 1 test/kiln_cms_web/role_expiry_test.exs
```

The default is one worker per four online schedulers, with a minimum of one
and a maximum of four. Choose 1–8 with `--partitions`. Reduce the count if
memory or database connections are tight. Each worker's pool allows twice
its scheduler count plus eight connections. Four workers with four schedulers
each allow 64 connections in total. Coverage needs extra memory and disk.
Use `--cover` on full runs to merge the raw coverage files and enforce the
same minimum as CI. Keep running `mix precommit` and the separate
`mix test --only table_lock` checks as usual.

The command prints the seed, worker wall times and slowest modules and
tests. Each run keeps logs and per-test JSONL files under
`_build/test/kiln_runs/<run-id>/`. Compare `summary.json` across runs
with the same seed and partition count. Module times sum test durations
in microseconds, so concurrent tests can add up to more than wall time.
For failures, inspect the numbered log and rerun the file with
`mix test path/to/test.exs --seed 123`. Remove old run directories when
you no longer need the logs and raw coverage data.

### Run the backup script tests under every shell and tar

`scripts/backup.sh`, `restore.sh` and `staging.sh` support bash 3.2 (macOS's
`/bin/bash`) and bsdtar as well as bash 5 and GNU tar, and refuse busybox tar.
The required `test` shards run them under bash 5 and GNU tar only, so the
`backup_scripts_portability` CI job runs the test files tagged
`:shell_portability` twice more: under bash 3.2.57 with GNU tar, and under
bash 5 with bsdtar. To run those legs yourself:

- **On a Mac**, `mix test test/scripts` already uses `/bin/bash` 3.2 for the
  bash 3.2 tests and bsdtar as `tar`. It is also the only place BSD
  `stat -f %z`, BSD `xargs` and bsdtar's AppleDouble (`._`) members are
  exercised; CI has no macOS leg.
- **On Linux, bash 3.2**: build it with `scripts/ci/build_bash32.sh <prefix>`
  (needs a C compiler, `make`, `curl` and `bison`; it downloads bash 3.2.57,
  checks its pinned SHA-256 and prints the built version). Then point the
  tests at it and put it first on `PATH`, so the scripts' own `bash` children
  run under it too:

  ```bash
  scripts/ci/build_bash32.sh "$HOME/.cache/kiln-bash32"
  mkdir -p /tmp/kiln-shim
  ln -sf "$HOME/.cache/kiln-bash32/bin/bash" /tmp/kiln-shim/bash
  KILN_BASH32="$HOME/.cache/kiln-bash32/bin/bash" KILN_EXPECT_BASH=3.2.57 \
    PATH="/tmp/kiln-shim:$PATH" mix test test/scripts --only shell_portability
  ```

- **On Linux, bsdtar**: install it (`libarchive-tools` on Debian and Ubuntu),
  link it as `tar` in a shim directory first on `PATH`, and set
  `KILN_EXPECT_TAR=bsdtar`.

The variables:

| Variable | Effect |
|---|---|
| `KILN_BASH32` | The bash 3.2 the bash 3.2 tests run. Unset, they use `/bin/bash` when it is 3.x and skip otherwise; set, a wrong path fails the tests instead of skipping them |
| `KILN_REQUIRE_BUSYBOX=1` | The busybox tar tests (tagged `:busybox_tar`) fail, rather than skip, when `busybox` is not on `PATH` |
| `KILN_EXPECT_BASH` | A version prefix, such as `3.2.57`. `test/scripts/shell_portability_test.exs` fails unless `bash` on `PATH` reports it and, with `KILN_BASH32` set, is that bash (a symlink to it counts) |
| `KILN_EXPECT_TAR` | Text that `tar --version` on `PATH` must contain, such as `bsdtar` |

The last two are there so a leg cannot pass while running the wrong tools.
Unset, those two tests skip. The busybox tests link busybox as `tar` in their
own stub directory, so any leg with `busybox` installed runs them; select
them alone with `mix test test/scripts --only busybox_tar`.

A new script test file whose script claims bash 3.2 joins these legs with
`@moduletag :shell_portability`; `.github/workflows/ci.yml` selects by the
tag, not by a file list. Gate a bash 3.2 test on `ShellTools.bash32()` and a
busybox test on `ShellTools.busybox?()` (`test/support/shell_tools.ex`), as
`test/scripts/backup_script_test.exs` does.

### Coverage

CI runs the suite under line coverage
([excoveralls](https://github.com/parroty/excoveralls)) and enforces a
**floor**, not a target: `minimum_coverage` in [`coveralls.json`](coveralls.json)
sits just under the number the full suite last measured, so coverage cannot
regress silently. When a PR raises the measured total by a whole point or more,
raise the floor to just under the new number in the same PR; never lower it to
turn a red build green — a build red on the floor is the regression it exists
to surface. In CI the suite runs under coverage across the `Test (shard n)`
jobs, each of which exports its raw `:cover` data; the `Coverage (full suite)`
job imports the lot, checks the floor on the union, uploads the HTML/JSON
report as the `coverage-report` artifact, and carries the per-directory
rollup in its job summary. A shard's own percentage is partial and means
nothing on its own — only the merged number is compared to the floor.
Locally:

```bash
mix coveralls.multiple --type json --type html   # full suite under cover; writes cover/
mix kiln.coverage.summary                        # one row per source directory
```

Cover-compiled modules run slower, so this takes longer than `mix test`. The
usual `mix test` / `mix precommit` do not measure coverage.

### Browser E2E (Playwright)

LiveView tests cover server-side events; the browser E2E suite (in `e2e/`)
drives a real headless Chromium through the editor — TipTap rich text,
SortableJS drag-reorder, the create → edit → publish → view-live journey,
content-list bulk actions, media upload + focal point, release create → ship
→ roll back, dynamic content-type creation, and comment threads with
`@mention`.
It runs in a dedicated `MIX_ENV=e2e` against its own `kiln_cms_e2e` database
(no SQL sandbox — the browser hits the server out-of-process).

```bash
cd e2e
npm install
npx playwright install chromium   # bundled browser; no system Chrome needed
npx playwright test               # boots the server itself, then runs the suite
```

Playwright's `webServer` runs `mix e2e.setup` (build assets + create/migrate/seed
the e2e DB) and then serves with `PHX_SERVER=true PORT=4002 mix phx.server`. To
run against a server you started yourself, set `E2E_NO_WEBSERVER=1`. CI runs this
suite as a separate `e2e` job (see [`.github/workflows/ci.yml`](.github/workflows/ci.yml)).

Locally the harness reuses a server already listening on the port
(`reuseExistingServer`), so after pulling a change to `config/e2e.exs` or the
seeds, stop that server (or check nothing else — a sibling worktree, say — is
holding `:4002`; `PORT=4012 POSTGRES_DB=kiln_cms_e2e_mine npx playwright test`
runs isolated). Several journeys depend on server-side state only a fresh boot
delivers: the media and release journeys need Oban queues running, the
`@mention` journey needs the Swoosh mailbox route and named demo users.

#### Refreshing the home page screenshots

The signed-out home page shows four console screenshots. They are captured
by a Playwright script that is not part of the suite, and the page never
serves the raw captures (#2165):

1. Seed the showcase content (`showcase_seeds.exs`), or the console is
   photographed empty.
2. Capture: `cd e2e && npx playwright test -c screenshots.config.js`. The
   2880x1800 JPEGs land in `e2e/screenshots/raw/` (gitignored).
3. Derive the shipped files: `scripts/optimize_home_images.sh` from the repo
   root (`home` for the screenshots only, `logo` for the default logo
   variants, `all` is the default). It writes the 720/1440 WebP files (plus
   `editor-2880.webp`) and the 1440-wide JPEG fallbacks under
   `priv/static/images/home/`. It needs `cwebp` (`brew install webp`) and
   either `sips` (macOS) or ImageMagick. `WEBP_QUALITY` (default 80) and
   `JPEG_QUALITY` (default 78) tune it.
4. Commit the files under `priv/static/images/home/`. CI does not run the
   script; `test/kiln_cms_web/home_image_weight_test.exs` checks the committed
   sizes, so copying a raw capture into `priv/static` fails the test.

`npx playwright test -c screenshots.config.js` with no file filter runs every
spec in `e2e/screenshots/`, so it also recaptures the guide screenshots below.
Pass a spec name to run one.

#### Adding screenshots to a guide

A guide's screenshots are captured by a Playwright spec, never by hand, so
they can be retaken when the screen changes. The guide that has them today
is [The editorial workflow](docs/editorial-workflow.md) (#2158); its spec is
the one to copy.

To recapture its eight images after a console change:

1. Capture: `cd e2e && npm ci && npx playwright test -c screenshots.config.js
   editorial-workflow`. Like the suite, it starts the e2e server on `:4002`
   or reuses one already running there. The spec signs in as the seeded
   editor and admin, checks that the editor sees **Submit for review** and no
   **Publish** (Team → Publishing off), and fails rather than photograph a
   site set up differently. The JPEGs land in
   `e2e/screenshots/raw/editorial-workflow/<n>-<name>.jpg` (gitignored), and
   the spec deletes its draft, from the trash too, when it ends.
2. Derive: `scripts/optimize_home_images.sh docs editorial-workflow` from the
   repo root writes `docs/images/editorial-workflow/<n>-<name>.webp`, at most
   1440 pixels wide, at `WEBP_QUALITY` (default 80). Bare `docs` derives
   every folder under `raw/`. It needs `cwebp` and either `sips` or
   ImageMagick, as for the home page.
3. Check: `mix test test/kiln_cms/docs/guide_images_test.exs` fails when an
   image is over 90 KB or 1600 pixels wide, a guide's images total over
   600 KB, there are more than eight, one has no alt text, is not a WebP or
   is not on a paragraph of its own, or a file in the folder is not shown by
   the guide.
4. Commit the WebP files. Never commit the raw captures.

To add screenshots to another guide:

- **Write the capture spec** under `e2e/screenshots/`, beside
  `editorial-workflow.spec.js`. Sign in with the fixtures from
  `e2e/tests/fixtures.js`, assert the starting state you mean to photograph,
  and wait on what the page renders, never on a timeout (see
  `e2e/README.md`). Write the raw files to `e2e/screenshots/raw/<guide>/`,
  where `<guide>` is the guide's basename (`docs/<guide>.md`), named
  `<n>-<name>.jpg`.
- **Number what the reader should look at** with
  `annotate(page, markers, shot)` from `e2e/screenshots/annotate.js`. It
  draws a ring and a numbered badge on each marked element (at most three
  per shot), takes the screenshot, and removes the overlay. Under each image
  in the guide, write a numbered list whose items match the badges; the
  picture itself carries no text.
- **Derive and budget the files.** Nothing to add:
  `scripts/optimize_home_images.sh docs <guide>` writes
  `docs/images/<guide>/`, and `test/kiln_cms/docs/guide_images_test.exs`
  holds every guide in `mix.exs` extras to the same budget the moment it
  links an image. Only a guide directly under `docs/` may have screenshots,
  and a folder under `docs/images/` with no guide of its name fails the test.
- **Publishing.** Nothing to set up. The publisher uploads each image as
  `<basename>-<first 12 hex of its sha256>.<ext>` and reuses an upload with
  that name on later runs, and a changed image republishes every guide that
  shows it. A run fails before writing anything when a linked image is
  missing or has no alt text. A replaced screenshot is a new media item, and
  the old one stays in kilncms.dev's media library until someone deletes it.
- **Images the publisher cannot show.** An image inside a sentence or a link
  publishes as its alt text, and a standalone image at an `http(s)` URL as a
  link to it. Keep screenshots as files in the repo, each on its own line.

## Commits & pull requests

- Branch off `main`; keep commits focused with a clear imperative subject line.
- Ensure `mix precommit` passes and update
  [`KilnCMS_Project_Plan.md`](KilnCMS_Project_Plan.md)'s TODO checklist when you
  complete a planned item.
- Open a PR against `main`; CI must be green before merge.

### Required checks

The "Require CI on main" ruleset names one status check, `Compile, lint,
scan & test` (the `ci` job in
[`.github/workflows/ci.yml`](.github/workflows/ci.yml)). That job runs nothing
itself: it fails when any job in its `needs:` list failed, was cancelled or
was skipped. So `ci.needs` is the list of required jobs:

- `Compile, lint & scan`, every `Test (shard n)`, `Coverage (full suite)`,
  `Dialyzer` and `Plugin SDK (kiln_plugin)`;
- `Documentation (mix docs)`, `Strict-tenancy smoke`, `Overlay drift
  (example)`, `Elixir client (kiln_client)`, `JS client (@kiln-cms/client)`
  and `Optional ML stack (semantic search)`.

The other jobs run on every PR and show their result, but a red one doesn't
block the merge: `Browser E2E (Playwright)` (it still flakes now and then),
`Dependency audit` (the advisory database changes on its own schedule, so it
can go red on a PR that touched no dependency), `Release image (build only)`
(it downloads release assets from GitHub), and the qpdf and ImageMagick script
jobs. The comment above the `ci` job records each reason.

Path-filtered workflows, such as `rankscore-overlay.yml`, run only when the
paths they list change, so they can't be required either.

To make a job required, add it to `ci.needs`, not to the ruleset. Give it a
job-level `timeout-minutes` as well, as every required job has: without one, a
hung step holds the required check for GitHub's six-hour default.
