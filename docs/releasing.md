# Releasing Kiln

Downstream projects pin this repo as a submodule and update between **tagged
releases** (`mix kiln.update`). That only works if tags exist and carry honest
upgrade notes — this is the checklist for cutting one.

## Why tag at all

`main` moves fast. A project that fast-forwards to whatever `main` is today
takes an unbounded, undocumented jump: new migrations against its live
database, possibly a changed overlay contract, and no place to have written
down "set this env var first". A tag is the unit that can carry that note.

## Versioning

Semver, interpreted for a CMS core that projects overlay (the full definition
lives at the top of [`CHANGELOG.md`](../CHANGELOG.md)):

| Bump | Means |
|---|---|
| **major** | the overlay contract broke — a `projects/<name>/` subproject needs code changes to compile |
| **minor** | new capability, overlays keep compiling; may add migrations |
| **patch** | fixes only |

The major rule is the one to be strict about. `mix kiln.update` refuses a major
jump without `--allow-major` precisely because it's promised to mean "your
subproject needs work" — bumping major for a merely large release trains
people to pass the flag reflexively.

### The plugin SDK (`kiln_plugin`)

The plugin contract ships in its own package,
[`sdk/kiln_plugin`](https://github.com/The-Verscienta/kiln_cms/blob/main/sdk/kiln_plugin/README.md) (#1909), released from its
own `kiln_plugin-vX.Y.Z` tags by `release-clients.yml`, not by a core release.
The core always builds against the copy in this repository, so a core release
needs nothing from Hex. Two things tie the two together:

- **A core release that changed `sdk/kiln_plugin` publishes the package too**:
  bump its `@version` and CHANGELOG before the release PR, and tag
  `kiln_plugin-vX.Y.Z` after the core tag — **on the commit just before the
  core release commit, never the release commit itself**. Any commit whose
  `sdk/kiln_plugin` matches the release's will do; check with
  `git diff <commit> vX.Y.Z -- sdk/kiln_plugin`, which must print nothing.
  Waiting for a commit after the release instead leaves the package
  unpublished until something else merges. A pinned site's `mix kiln.update` reads the
  pin's version from the tags on its commit, and before 1.7.0 it read only
  the one `git describe --exact-match` names: `kiln_plugin-v1.3.0` on v1.6.0's
  commit made every 1.6.0 pin read as untagged. Third-party plugins resolve the
  contract from Hex, and `mix kiln.plugins.doctor` checks their requirement
  against the bundled version, so a core that bundles an unpublished
  `kiln_plugin` version can't be targeted by anyone else.
- **Publish `kiln_plugin` before the core's docs are next published.** The
  core's reference no longer contains the contract modules: every
  `Kiln.Plugin`/`Kiln.Block`/`Kiln.FieldType` reference in it links to
  hexdocs.pm/kiln_plugin, which 404s until the first publish.

SemVer for the package mirrors the core's contract: a minor adds (a callback
with a default, a DSL option), a major only alongside a core major.

## Documenting a release

Each pull request documents its own change: its changelog entry and its
guide, written by its author (or the `documenter` agent) when it merges. That
is not enough by release time, for three reasons:

- **Guides drift.** A guide is accurate the day its feature merges. A later
  pull request that changes a default, a label or a response shape updates the
  guide it is thinking about, and can miss the other three that mention it.
- **Nobody writes the overview.** The changelog lists every change, one line
  each, and the long form explains why each was made. Neither one shows a
  reader what is new in the release or how to use it.
- **Known bugs go unrecorded.** A bug found during the canary that does not
  block the release, or a fix deferred to the next one, is in an issue that no
  upgrading operator will read.

So every minor and major release gets a documentation pass. Start it once the
release's scope is frozen, before the first candidate, so the candidate's
canary publishes the new docs to kilncms.dev and they get read. Finish it
before the final release. A patch release that only fixes things needs only
step 4. `/release-docs` (in `.claude/commands/`) runs steps 1 to 4 with
agents and stops before committing. The steps:

1. **List what shipped.** Everything merged since the last release:

   ```bash
   git log --first-parent --format='%h %s' vA.B.C..origin/main
   ```

   and the `## [Unreleased]` summary lines in `CHANGELOG.md`. Each line under
   Added, Changed, Breaking, Removed and Deprecated is a feature whose
   documentation the next step checks.

2. **Check every affected guide against the release.** For each change,
   find every guide that describes the area, not only the one its pull
   request edited (`git grep -l` the feature's names, labels and env vars
   across `docs/` and `README.md`). Read each one against the code at
   `origin/main` and fix whatever is no longer true:

   - UI labels, menu paths and the role each action needs;
   - defaults, limits and env vars. [`environment-variables.md`](environment-variables.md)
     lists every env var, and [`system-requirements.md`](system-requirements.md)
     lists what a host needs;
   - request and response examples, and the regenerated API specs
     (`mix kiln.api.specs`);
   - anything removed or deprecated: delete it from the guides, or mark it
     deprecated with its replacement;
   - the entry points, [`getting-started.md`](getting-started.md),
     [`reading-paths.md`](reading-paths.md) and the README's feature list,
     for any headline feature that should be on them.

   A guide whose area changed in the range but whose file did not is the
   likeliest one to be stale. Compare the two lists:

   ```bash
   git diff --stat vA.B.C..origin/main -- lib/ | sort -k3 -nr | head -40
   git diff --stat vA.B.C..origin/main -- docs/ README.md
   ```

3. **Write the release's What's new guide**, `docs/whats-new/vX.Y.md`, from
   [`docs/whats-new/TEMPLATE.md`](https://github.com/The-Verscienta/kiln_cms/blob/main/docs/whats-new/TEMPLATE.md).
   It is the page a reader opens first. It covers each headline feature with
   a working example and a link to its guide, what works differently, every
   breaking change with the code before and after, deprecations, known
   issues, and which guides changed. `mix.exs` picks the file up by its name,
   so ExDoc and kilncms.dev/docs list it under *What's new* with no other
   change. Run every example, or copy its shape from a test.

   Then link it from the release's changelog entry, as the release's
   preamble, so CHANGELOG.md, the GitHub release and kilncms.dev/releases all
   lead with it:

   ```markdown
   ## [X.Y.0] - YYYY-MM-DD

   What's new, with examples and migration steps: [docs/whats-new/vX.Y.md](docs/whats-new/vX.Y.md).
   ```

   `mix kiln.changelog --condense` keeps a release's preamble as written.

4. **Record the known issues.** Every bug the release ships with that a
   user or operator could hit goes under `### Known issues` in the release's
   changelog entry (under `## [Unreleased]` while it is a candidate). Sources:
   open `bug` issues that reproduce on the release
   (`gh issue list --label bug --state open`), canary and rehearsal findings
   that did not block it, and fixes deferred out of it. Write each one as a
   note: the symptom in bold, as a user would describe it, then who is
   affected, the workaround, and the tracking issue. An invented example:

   ```markdown
   ### Known issues

   - **Exporting a site with more than 10,000 entries times out.** Affects
     `mix kiln.export.content` without `--type`. Until it is fixed, export
     one content type at a time with `--type`. ([#1234](https://github.com/The-Verscienta/kiln_cms/issues/1234))
   ```

   `mix kiln.update` prints the target release's Known issues next to its
   Upgrade notes and Breaking sections, so this list is what an operator sees
   before deciding to upgrade. An earlier release's known issues are not
   printed: by the target, each one was either fixed (and its Fixed section
   says so) or is still open, and then belongs on the target's own list too.
   A known issue carried forward can keep its summary's link to the earlier
   release's long form (`docs/changelog/vA.B.C.md#anchor`): `--condense` leaves
   that link and that release's archive as they are, and adds no block to the
   new archive for it.
   Copy the list into the What's new guide. When a patch fixes one, the patch
   says so under Fixed, and the guide marks it **Fixed in X.Y.Z** without
   removing it. A released changelog section is never edited.

5. **Check the docs build.** `mix docs` must finish without warnings, and
   `mix test test/kiln_cms/docs test/scripts/publish_docs_test.exs` checks
   the links between guides and what the publisher will put on /docs.

## Cutting a release

1. **Confirm CI is green on `main`.** The `overlay_drift` job is the one that
   matters most here: it builds the in-tree `example` overlay against the
   core, so a green run is evidence the overlay contract still holds.

   It is not evidence the *upgrade* works. Run the **Upgrade rehearsal**
   workflow (Actions → Upgrade rehearsal → Run workflow; it also runs weekly)
   on `main` too. For each of the last few releases it pins a scratch project
   at that tag, seeds it, and runs that release's own `mix kiln.update` to
   `main`, tagged locally as the next `-rc.0`. Then it rebuilds with the
   project's unchanged overlay, migrates, runs `mix kiln.blocks.backfill` and
   reads every row back. It also checks that each old release prints the
   Upgrade notes `upgrade_notes/3` expects for its range. A release from an
   older major (0.12.1 → 1.x, picked with the workflow's `tags` input) is
   rehearsed with `--allow-major`, as a downstream would pass it once it has
   read the notes; the major-version guard itself is covered by
   `kiln.update`'s own tests. To run one
   locally (it uses its own `kiln_cms_test_rehearse_*` database and drops it
   afterwards):

   ```bash
   CANDIDATE_REF=origin/main scripts/upgrade_rehearsal/rehearse.sh v0.11.0
   ```

   If the release had candidates, the last one must also have passed its
   canary on kilncms.dev (step 5 of
   [Cutting a release candidate](#cutting-a-release-candidate)). If `main`
   has moved since that candidate in anything but the changelog, the
   version and the deploy templates, the change was never canaried: cut
   another candidate, or say in the release commit why it needs none.

   **The dependency audit must be green on the locks you are about to
   release.** It isn't part of the required check, so a green pull request
   doesn't prove it. Run it on `main` (or on the release branch) and wait for
   it:

   ```bash
   gh workflow run dependency-audit-nightly.yml --ref main -f scope=shipped
   gh run list --workflow dependency-audit-nightly.yml --event workflow_dispatch \
     --json headSha,headBranch,status,conclusion,createdAt --limit 3
   ```

   Check that the run you read is the one you started: its time and `headSha`.
   A new run takes a few seconds to appear in the list.

   `shipped` is what the image runs: the root `mix.lock` and the production
   dependencies in `assets/`. For a red one, upgrade the dependency. If no
   fixed release exists, acknowledge the advisory with the reason it doesn't
   matter here: in [`mix.exs`](../mix.exs) (`hex: [ignore_advisories: …]`) for
   `mix hex.audit`, and with `--ignore-advisory-ids` in the script for
   `mix deps.audit` if it reports it too. npm has no such list, so an npm
   advisory without a fix needs the override in step 6.
   `scripts/ci/audit_dependencies.sh --shipped` runs the same checks locally.

   The nightly run audits every lockfile in the repository, and keeps an open
   issue, "Nightly dependency audit is failing", while one is red. A finding
   there that isn't in what we ship (the SDKs, the examples, a development
   tool) doesn't hold up a release. Fix it on its own.

   The [documentation pass](#documenting-a-release) must be finished too: the
   guides checked, the What's new guide written, and the known issues
   recorded.

2. **Write the changelog entry.** Move `## [Unreleased]` items into a new
   `## [X.Y.Z]` section, and rename `docs/changelog/unreleased.md` to
   `docs/changelog/vX.Y.Z.md` — it already holds the long form of everything
   in that section.

   Add an `### Upgrade notes` subsection if — and only if — moving to this
   release needs more than a rebuild:

   - a manual backfill or reindex step, and whether it can run after deploy;
   - a migration that rewrites or drops data (say so, and say it's not
     reversible by rolling the pin back);
   - anything else to do against a *deployed* instance.

   Add a `### Breaking` subsection for anything that changes an observable
   contract or forces a change on the operator:

   - a new required env var or config key, or one whose default flipped;
   - a response shape, status code or route that changed;
   - anything a subproject must change to keep compiling.

   Keep the `### Known issues` subsection from the
   [documentation pass](#documenting-a-release), and check that every issue on
   it is still open. Start the release's entry with the one-line link to its
   What's new guide.

   Write all three as imperative steps or plain symptoms. Upgrade notes,
   Breaking and the target's Known issues are the **only** thing
   `mix kiln.update` prints before it moves anyone's pin (#1325), so they are
   the last chance to warn an operator — and everything else you want to say
   belongs in the entry itself, which the next step files away.

3. **Condense and check.**

   ```bash
   mix kiln.changelog --condense
   mix kiln.changelog --verify HEAD
   ```

   `--condense` rewrites each entry in `CHANGELOG.md` down to its own opening
   line plus a link to the long form under `docs/changelog/`. `--verify` then
   proves, paragraph by paragraph, that nothing was dropped on the way — run
   it before you commit, not after.

   `--condense` rewrites only `## [Unreleased]` and the release you are
   cutting. Every section whose `vX.Y.Z` tag exists is written back byte for
   byte, and its `docs/changelog/vX.Y.Z.md` is left alone, because a released
   section is never edited. So run it before you tag, and with the tags
   fetched (`git fetch --tags`): without them every section counts as
   unreleased and is condensed. Released sections are not condensed
   retroactively. 1.12.1 through 1.14.1 shipped while `--condense` was broken
   (#3404), so they keep their entries in full; they stay that way (#3653).

   In every section but Upgrade notes, Breaking and Known issues, only `- `
   bullets and their two-space-indented continuation lines count as entries.
   `mix kiln.changelog --check` fails on any other non-blank line there
   (a paragraph, a `* ` bullet, an unindented continuation), naming the
   release, the section and the line number, with
   "(n) line(s) belong to no entry". `--condense` prints the same report and
   writes nothing, so fix those lines first: start each entry with `- ` and
   indent its continuation lines by two spaces.

4. **Bump the version** in [`mix.exs`](../mix.exs). This is what a running
   instance reports (`Kiln.Version`) and what the update check compares
   against, so it must match the tag.

   Then regenerate the committed API specs, whose OpenAPI document states the
   version as `info.version`:

   ```bash
   mix kiln.api.specs
   ```

   CI's documentation job fails the release PR if you forget.

   Then bump the image tag in the one-click deploy templates, which pin an
   exact version so a stranger's first deploy is reproducible (#1529). Nothing
   gates these — a missed one silently keeps handing new users the previous
   release:

   - [`render.yaml`](../render.yaml)
   - [`fly.toml`](../fly.toml)
   - [`.do/app.yaml`](../.do/app.yaml)
   - the Railway recipe in [`docs/deploy-platforms.md`](deploy-platforms.md)

   and the `Stable (vX.Y.Z)` line (and the exact-pin example below it) in
   [`README.md`](https://github.com/The-Verscienta/kiln_cms/blob/main/README.md).
   The
   `:latest` references in `README.md` and `docs/getting-started.md` float on
   purpose — leave them.

   ```bash
   git grep -nE '(^|[^0-9.])v?0\.9\.0([^0-9.]|$)'   # the version you just left
   ```

   Then write the release's entry in
   [`rel/release_manifest.exs`](https://github.com/The-Verscienta/kiln_cms/blob/main/rel/release_manifest.exs)
   and build the manifest, which is what the release workflow will do with
   the tag ([The release manifest](#the-release-manifest)):

   ```bash
   mix kiln.release.manifest
   mix kiln.migrations.check --patch-release   # checks nothing unless this is a patch
   ```

   A minor or major release with no entry fails here, and would fail in the
   release workflow after the tag is public.

5. **Commit, tag, push.** Don't tag while the `shipped` audit from step 1 is
   red, and run it again if `mix.lock` or `assets/package-lock.json` changed
   since. This is the check that counts: `mix kiln.update` offers a tag as soon
   as it is pushed, whatever the release workflow says about it afterwards.

   ```bash
   git commit -am "chore: release vX.Y.Z"
   git tag vX.Y.Z
   git push origin main vX.Y.Z
   ```

   Name the tag. `--tags` would push every tag in your checkout, such as one
   kept back for a security release.

6. **Watch the release image publish.** Pushing the tag starts
   [`.github/workflows/release.yml`](https://github.com/The-Verscienta/kiln_cms/blob/main/.github/workflows/release.yml),
   which builds the release image and pushes it to
   `ghcr.io/the-verscienta/kiln_cms` as `X.Y.Z` and `latest`, and from 1.0.0
   also as the floating major `X` (`1`). It is stamped with the commit and
   build date. A release candidate gets only its exact tag (see
   [below](#cutting-a-release-candidate)), and so does a patch on an older
   line (see [Patch releases and backports](#patch-releases-and-backports)).
   It authenticates as `GITHUB_TOKEN`.

   Only a repository admin can push a `v*` tag: a tag ruleset ("Version
   tags: admins only") refuses anyone else's, and refuses moving or deleting
   one.

   **Approve the run.** The job runs in the `release` environment and waits
   for a required reviewer before it builds anything (the Actions run page →
   **Review deployments**). A `gh run watch` started before the approval
   waits with it. After the push the job signs a statement of where the
   image was built, and its summary prints the image's digest.

   Before the approval is asked for, a `manifest` job builds the
   [release manifest](#the-release-manifest) and, for a patch, checks that
   it carries no contract-phase migration. If that job fails nothing is
   published: fix the tree and cut the next patch, as for a failed audit.
   After the push the image job signs the manifest for the same digest.

   **Then verify the statement**, with the command in
   [Verifying the published image](deploy.md#verifying-the-published-image).
   A release whose image does not verify is not finished: re-run all jobs,
   which audits, builds, pushes and signs again.

   It audits the tagged commit's `mix.lock` and the production dependencies in
   `assets/` first, and publishes nothing when that fails. If a download
   failed, re-run all jobs: the image job refuses an audit from an earlier
   attempt. If an advisory landed between step 1 and the
   tag, take the fix and cut the next patch. To publish anyway, say why:

   ```bash
   gh workflow run release.yml --ref vX.Y.Z -f audit_override="why this ships"
   ```

   The reason is shown in the run's summary. This only works on a release tag.

   The version bump in `mix.exs` invalidates the dep layer, but the build
   reads `main`'s cache for the rest: v0.9.0's took about nine minutes. Check
   the run before announcing the release.

   **Then check that a stranger can pull it.** A private image fails
   `docker pull` with a 403 for everyone but the maintainer, while the workflow
   reports success, because it pushed fine. This asks the registry as an
   anonymous client, with nothing to log out of first:

   ```bash
   tok=$(curl -s "https://ghcr.io/token?scope=repository:the-verscienta/kiln_cms:pull" \
     | python3 -c 'import sys, json; print(json.load(sys.stdin).get("token", ""))')
   curl -s -o /dev/null -w "%{http_code}\n" -H "Authorization: Bearer $tok" \
     -H "Accept: application/vnd.oci.image.index.v1+json" \
     https://ghcr.io/v2/the-verscienta/kiln_cms/manifests/X.Y.Z
   ```

   `200` means it is public. If it is `401` or `403`, open the package
   (repository → Packages → `kiln_cms`) → *Package settings* → **Change
   visibility → Public**.

   GitHub's documentation says a new package starts **private** and does not
   take its repository's visibility. The first publish here did not work that
   way: v0.9.0's image, pushed by this workflow from this public repository,
   answered `200` straight after the build, with nobody having changed its
   settings. Run the check anyway rather than rely on either behaviour.

   Only `vX.Y.Z` tags trigger it. A scratch or rescue tag publishes nothing,
   which is the same rule `mix kiln.update` applies to tags it cannot parse.

7. **Publish a GitHub release** for the tag. This is not optional: `mix
   kiln.update` reads git tags, but the admin update page (`Kiln.Updates`)
   reads the *releases* API, because a running container has no checkout. A
   tag with no release leaves every deployed instance reporting "up to date"
   while a newer version exists. (The page asks kilncms.dev's release feed
   first and the releases API only as a fallback (#1877), but the feed is
   itself published from the GitHub release, so the release is still the
   step that makes a version visible.)

   Paste the changelog section in as the release body. Its first line links
   the What's new guide, so the release page leads with it.

   Publishing it also runs `.github/workflows/publish-releases.yml`, which
   posts the release's notes (`docs/changelog/vX.Y.Z.md`) to kilncms.dev at
   `/releases/<version>` and relists `/releases` (#1870). Publish the release
   yourself, with `gh` or the web UI: a release created by a workflow's
   `GITHUB_TOKEN` starts no other workflow, so this one would not run. The
   job reads `main`, so the tag must be on it. A pre-release is skipped.
   If it fails, fix the cause and re-run it from the Actions tab with the
   version as input.

8. **Verify** from a project checkout:

   ```bash
   cd <your kiln checkout> && git fetch --tags && mix kiln.update --check
   ```

## Cutting a release candidate

A release candidate lets downstreams rehearse a release — the 1.0 upgrade in
particular — before anyone's default update lands on it. Nothing floats onto a
candidate by accident (#1541): each place that picks "the newest release"
skips pre-releases, and each one has an explicit way in.

1. **Tag it `vX.Y.Z-rc.N`** — the version it is a candidate *for*, then
   `-rc.1`, `-rc.2`, …. By semver `1.0.0-rc.1` sorts below `1.0.0` and above
   every earlier release, which is exactly why the tools below must be told
   about it. The `-` is what every one of them looks for, so do not spell a
   candidate any other way (`v1.0.0rc1` does not parse as a version at all).

2. **Leave the changelog under `## [Unreleased]`.** Do not condense, do not
   rename `docs/changelog/unreleased.md`, do not add a `## [X.Y.Z-rc.N]`
   section — the final release does all of that, once. `mix kiln.update` reads
   `[Unreleased]` as the candidate's own notes when the target is a
   pre-release, so its Breaking and Upgrade notes still print before a pin
   moves. Do bump `mix.exs` to `X.Y.Z-rc.N`, so an instance on the candidate
   reports what it is running.

   The task that runs is the one in the checkout being *moved*, though, and
   only 0.12 and later read `[Unreleased]` that way. A project on 0.11 or
   older moving to a 0.12 candidate is shown **no** notes for it: its task
   prints the earlier releases' notes, and then moves the pin anyway. The
   upgrade rehearsal (#1540) caught this for every release from 0.5.0 to
   0.11.0. So for a 0.12 candidate, paste its `### Upgrade notes` and
   `### Breaking` into the pre-release's notes (step 4) and say so where the
   candidate is announced. From 0.12 on, the notes print as described.

3. **Audit, tag and push** as in [steps 1 and 5](#cutting-a-release), with the
   candidate's name. `release.yml` publishes the image as `X.Y.Z-rc.N` only: `latest`
   stays on the previous final release, so `docker pull …:latest` and the
   `:latest` references in the README are unaffected.

4. **Publish the GitHub release as a pre-release:**

   ```bash
   gh release create vX.Y.Z-rc.N --prerelease --title "vX.Y.Z-rc.N" --notes "…"
   ```

   `--prerelease` is what keeps it off every deployed instance's admin update
   page: `Kiln.Updates` asks `releases/latest`, which GitHub defines as the
   newest release that is *not* a pre-release. A candidate published without
   the flag would become "latest"; the update check then refuses it
   (`{:error, :prerelease}`) rather than telling anyone to install it, but the
   page can no longer report on the final release either — fix it with
   `gh release edit vX.Y.Z-rc.N --prerelease`.

5. **Canary it on kilncms.dev** (#1869). kilncms.dev is the one Kiln
   instance the project runs with real editors and real traffic, so it is
   where a candidate first meets a live database. Beta testers exercise the
   features. The canary catches what only an upgrade shows: an
   expand/contract mistake, a new boot warning, the cache under real load.

   First check the migrations over the whole range, from the release
   kilncms.dev runs now:

   ```bash
   mix kiln.migrations.check --base vA.B.C   # the release kilncms.dev runs
   ```

   CI judged each pull request's migrations on their own. This judges them
   together, and it must pass, because it is what makes the rollback below
   safe. Then take a backup (`scripts/backup.sh`), point the kilncms.dev app
   at `ghcr.io/the-verscienta/kiln_cms:X.Y.Z-rc.N` (or, where the platform
   builds from source, at the `vX.Y.Z-rc.N` tag), and redeploy. Migrations
   run on boot.

   Let it soak for about **48 hours**, including a working day of editing
   and a docs publish (`publish-docs.yml` writes every guide through the
   API). Then compare it with the previous release over the same hours of
   the week:

   - the boot log: `bin/migrate` finished, and no boot warning is new
     (they go to stderr only, so read the container log);
   - Sentry, when `SENTRY_DSN` is set, and the log's `[error]` lines;
   - headless API and editor save p95, from the panels in
     [`observability.md`](observability.md) (which need
     `KILN_METRICS_ENABLED`);
   - Oban failures.

   **What blocks the final:**

   - a migration that fails on boot, or has to be finished by hand;
   - a new error class: an exception, Sentry issue or `[error]` line the
     previous release did not produce, however rare;
   - a p95 regression on the headless API or editor save against the
     previous release, and any p95 over its target in
     [`performance.md`](performance.md#slo-targets).

   Fix it on `main`, cut `-rc.N+1`, and canary that one from the start. A
   blocker found on hour 47 restarts the 48.

   **Rolling back** is pointing the app at the previous release's image
   and redeploying. Do not run the down migrations. The range passed
   `mix kiln.migrations.check`, so the previous release runs against the
   migrated schema, as the old nodes of a rolling deploy do (see
   [Migrations: expand, migrate, contract](#migrations-expand-migrate-contract)).
   Two things do not go back with the image: rows a migration rewrote (the
   candidate's Upgrade notes name them), and Oban jobs queued for a worker
   only the candidate has, which fail on the previous release until their
   attempts run out. Some releases need a step before the rollback, such as
   [draining platform notices](#rolling-back-past-platform-notices); the
   candidate's Upgrade notes say so.

   `demo.kilncms.dev` does not take candidates. It resets to a golden
   snapshot ([`demo-mode.md`](demo-mode.md)) that would need recapturing for
   each one, so it moves to the final release once that is published.

**How a downstream opts in.** A plain `mix kiln.update` never targets a
candidate. To try one:

```bash
mix kiln.update --to vX.Y.Z-rc.N    # exactly that candidate
mix kiln.update --pre               # the newest release, candidates included
```

The major-version guard still applies — `0.12.0 → 1.0.0-rc.1` needs
`--allow-major` like the final would. A pin left on a candidate stays there
under a plain update until the final release overtakes it (the task reports
the pin as ahead rather than downgrading it), and then moves to the final as
usual.

The client SDKs follow the same rule: a `client-js-vX.Y.Z-rc.N` tag publishes
to npm under the `next` dist-tag rather than `latest`, and Hex never resolves
a `kiln_client` pre-release unless a requirement names one.

## The release manifest

Every release image carries a second signed statement beside its build
provenance: the release manifest. It tells an updater what it may do with
the release without asking anyone ([ADR 0121](decisions/0121-a-running-kiln-only-asks-for-an-upgrade-and-an-updater-outside-it-verifies-the-signed-release-and-swaps-the-image.md)). No updater
exists yet, so today nothing acts on a manifest. Its one reader is in the
image already: [the policy command](#the-policy-command). The manifest is
written from the first release on so that every release an updater will
ever meet has one.

`mix kiln.release.manifest` prints it for the version in `mix.exs`:

```json
{
  "schema": 1,
  "version": "1.19.1",
  "released_at": "2027-01-06T14:00:00Z",
  "security": {"fix": true, "advisories": ["GHSA-xxxx-xxxx-xxxx"]},
  "auto_apply": {"from": ">= 1.19.0 and < 1.19.1", "not_before": "2027-01-06T20:00:00Z"},
  "rollback_to": ">= 1.19.0 and < 1.19.1",
  "operator_action": [],
  "notes_url": "https://github.com/The-Verscienta/kiln_cms/releases/tag/v1.19.1"
}
```

It is built from two files in the tagged tree:

- **`CHANGELOG.md`.** `security.fix` is true when the release's section has
  a `### Security` heading, and `security.advisories` are the `GHSA-…`
  identifiers that section names. Nothing to write.
- **`rel/release_manifest.exs`**, a map of version to what a person declares
  about that release. The file's header has an example of every key.

What to declare:

| Key | Write it when | If you leave it out |
| --- | --- | --- |
| `operator_action` | Always, for a minor or major release and its candidates. A list with one line per thing an operator must do beyond swapping the image, taken from the release's Upgrade notes. `[]` says there is nothing. | The build fails for a minor or major. A patch means `[]`. |
| `rollback_to` | You have read the release's "Rolling back past …" notes and the previous release runs on this release's database. A version requirement, like `">= 1.19.0 and < 1.19.1"`. | An updater has no automatic way back and says so before it upgrades. |
| `auto_apply` | A final patch that is a security fix and asks nothing of the operator. `true` means every earlier patch of its minor, six hours after publishing. `%{from: "…", delay_hours: 1}` changes either. | The release is never applied unattended. |
| `security`, `advisories` | The changelog is wrong for this purpose: a `### Security` section that holds hardening and no fix (`security: false`), or an advisory the section does not name. | The changelog decides. |

Every default is the careful one: a forgotten key makes an updater do less.
The build refuses a declaration that contradicts itself, such as
`auto_apply` on a minor release, on a release that is not a security fix,
or on one with an `operator_action` of its own.

`operator_action` is cumulative. The manifest lists every declared action
from the first release of the previous minor on, each with the version that
introduced it, because a site may be several releases behind the one it
upgrades to. So keep the entries of the current and the previous minor in
the file.

In the release workflow the manifest is built before the approval and
signed after it. `released_at` and `auto_apply.not_before` are moved to the
moment of publishing, so the hours an approval waits are not taken out of
the delay.

To read a published release's manifest:

```bash
gh attestation verify oci://ghcr.io/the-verscienta/kiln_cms:X.Y.Z \
  --repo The-Verscienta/kiln_cms \
  --signer-workflow The-Verscienta/kiln_cms/.github/workflows/release.yml \
  --source-ref refs/tags/vX.Y.Z \
  --deny-self-hosted-runners \
  --predicate-type https://kilncms.dev/attestations/release-manifest/v1 \
  --format json --jq '.[].verificationResult.statement.predicate'
```

Releases up to 1.18.1 have none.

### Changing the manifest format

The manifest of a new release is read by the policy command of an **older**
one: the image a site already runs decides whether it may move to the next.
So the format changes under three rules.

- **`schema` stays `1`.** The policy refuses a manifest with any other
  value, so raising it would cut every site off from the release.
- **A new field is ignored by older releases.** That is all an additive
  field needs. It must be safe for an older updater not to know about it.
- **A field that must restrict older updaters raises `requires.policy`.**
  The manifest gains `"requires": {"policy": N}`, where `N` is the policy
  level (`Kiln.Release.UpgradePolicy.policy_level/0`) of the first release
  that understands the field. A site whose image carries a lower level
  refuses the release with `policy_too_old` and upgrades nothing. The first
  level is `1`, and a manifest with no `requires.policy` asks for nothing.

A site refused that way needs a way forward, and it has to exist **before**
the release that raises the level: a patch of the older line that carries
the newer policy and does not itself require it. The site takes that patch
first (its own policy allows a patch of its minor), and then holds the
level the next release asks for. Cutting that patch is part of raising the
level, for every line still supported.

`mix kiln.release.manifest` writes no `requires` today, and
`rel/release_manifest.exs` has no key for it. Add both with the first field
that needs them.

### Re-running the release workflow

One digest carries one manifest, and the policy refuses a digest that
carries two. A re-run cannot produce that:

- "Re-run failed jobs" on the image job alone is refused by its first step,
  which requires the dependency audit of the same attempt.
- "Re-run all jobs", and a second `workflow_dispatch` on the tag, build the
  image again. The build stamp (`BUILD_DATE`, to the second) is in the
  image, and the runner stage is never taken from cache, so the result is a
  new digest, which gets its own manifest.

What a second run does do is move the registry's `X.Y.Z` tag to the new
digest. Both digests are then signed releases of the same version, with
different `released_at` and `not_before` times, and a site that took the
first one is not offered the second (`already_running`). So **once the
"Attest the release manifest" step has succeeded, the release is published:
do not run the workflow for that tag again**, even when a later step of the
job failed. Fix what failed in the next release.

## Withdrawing a release

For a release that turns out to be broken while sites are still taking it
automatically. A withdrawal is a signed statement for the release image's
digest that tells an updater not to apply it unattended. It does nothing
else: the image stays published, a site already on the release stays on it,
and an admin can still choose it. To replace the release, cut the next
patch.

Run it from the release's own tag, with one line an admin will read:

```bash
gh workflow run withdraw-release.yml --ref vX.Y.Z -f reason="Breaks sign-in on sites with SSO"
```

Then approve the run, as for a release. It needs the same `release`
environment, which only deploys from `v*.*.*` tags, so a run from a branch
is refused. The job finds the digest behind the registry's `X.Y.Z` tag,
checks that digest has the provenance `release.yml` signed for `vX.Y.Z`,
and signs
`{"schema": 1, "version": "X.Y.Z", "withdrawn_at": "…", "scope": "auto_apply", "reason": "…"}`
for it, under the predicate type
`https://kilncms.dev/attestations/release-withdrawal/v1`.

- **Only a final release** can be withdrawn. A candidate is never applied
  automatically.
- **Only a release whose tag has the workflow.** Releases up to 1.18.1
  cannot be withdrawn this way, and have no manifest for an updater to act
  on either.
- **There is no undo.** A statement in a transparency log cannot be taken
  back. Cut the next patch.
- **It is not an advisory.** A release with a security flaw gets a GitHub
  security advisory, which is what sites show their admins
  ([Security notices for Kiln](security-posture.md#security-notices-for-kiln)).

Why this is a signed statement and not a field on the kilncms.dev release
feed: the feed is content written with an API key, and whoever held that
key could stop security patches on every site at once.

## The policy command

`bin/upgrade-policy` is the part of an updater that decides
([ADR 0121](decisions/0121-a-running-kiln-only-asks-for-an-upgrade-and-an-updater-outside-it-verifies-the-signed-release-and-swaps-the-image.md)). It ships in the image and is run from the
image a site **already runs**, which the updater has verified:

```bash
docker run --rm --network none --read-only -i IMAGE@DIGEST bin/upgrade-policy decide < input.json
```

It needs no environment, no secret, no database and no network, and it
writes nothing. The updater's script verifies signatures with `cosign` and
copies what it verified into the input. Every comparison and every rule is
in the command (`Kiln.Release.UpgradePolicy`), so the script never reads a
manifest.

The command is **Experimental** until an updater ships
([stability table](overlay-contract.md)). It is built to stay as it is: the
first release that carries it is the oldest one an updater can upgrade
from, and that release's copy is the one that decides. What can change
later is listed under [What is frozen](#what-is-frozen).

**It verifies no signature.** A statement counts when its signing
certificate *names* GitHub Actions as its issuer, a GitHub-hosted runner, the
trusted repository's workflow, a version tag and the `release` environment.
That the certificate is Sigstore's, that it signed
the statement, and that the statement is about this digest are the
script's to check before it calls the command.

### Commands and exit codes

Two commands, `decide` and `reach`. Each reads one JSON object on standard
input and writes exactly one JSON object and a line break on standard
output. Nothing else is written there; diagnostics go to standard error.

| Exit | Meaning |
| --- | --- |
| `0` | `decide` answered `apply`, or `reach` answered. Nothing else exits `0` |
| `2` | The input could not be used: not JSON, not an object, an input `version` the release does not know, an unknown command, a missing or mistyped key, or more than the [limits](#limits) allow. The object has `error` (`invalid_json`, `unsupported_version`, `unknown_command`, `invalid_input` or `input_too_large`) and `detail` |
| `3` | `decide` answered `refuse`, or `reach` could not identify the running image |
| `4` | `decide` answered `wait` |
| `70` | The command failed. Either it crashed, and the object is `{"version": 1, "policy_level": 1, "error": "crash", "detail": "…"}` with the reason on standard error; or the answer could not be written, or the script is not inside a release it can enter, and standard output is empty. Treat it as a refusal |
| any other | The VM or the shell failed before the command ran. Treat it as a refusal |

**An updater applies only on exit `0` together with an object that parses
and whose `decision` is `apply`.** Exit `0` with empty output, output that is
not one JSON object, or an object that says anything else is a refusal. The
command exits `70` when it cannot write its answer, but an updater must not
rely on that alone.

The input carries `"version": 1`. Another value is exit `2`; keys the
release does not know are ignored. The output carries `"version": 1` and
`"policy_level"`.

### `decide`: the input

```json
{
  "version": 1,
  "settings": {
    "repository": "The-Verscienta/kiln_cms",
    "auto_patches": true,
    "maintenance_window": {"start": "02:00", "end": "04:00"},
    "spread_offset_seconds": 5400
  },
  "now": "2027-01-06T21:30:00Z",
  "trigger": "button",
  "target_version": "1.19.1",
  "running": {
    "attestations": [{"predicate": {}, "certificate": "MIIG…"}]
  },
  "candidate": {
    "version": "1.19.1",
    "attestations": [{"predicate": {}, "certificate": "MIIG…"}],
    "withdrawals": []
  }
}
```

| Key | Required | Meaning |
| --- | --- | --- |
| `settings.repository` | yes | The repository the operator trusts, `owner/name` on github.com. It comes from the updater's own configuration, never from the app or a registry |
| `settings.auto_patches` | yes | Whether the operator turned automatic security patches on |
| `settings.maintenance_window` | no | `start` and `end` as `HH:MM` in **UTC**, two different times. The window includes `start` and excludes `end`, and may wrap midnight (`22:00` to `02:00`). It holds back automatic application only |
| `settings.spread_offset_seconds` | no | This site's own place in the spread: a whole number of seconds from `0` to `2592000` that the updater picks once and keeps. It is added to the release's `not_before` |
| `now` | yes | The time in UTC, written `YYYY-MM-DDTHH:MM:SSZ`, with or without a fraction of a second (`2027-01-06T21:30:00.250Z`). The `T` and the `Z` are required as written: a space between date and time, a lower-case letter or a numeric offset (`+00:00`) is input that cannot be used. A manifest's `released_at` and `auto_apply.not_before` are held to the same form, and one that is not is `invalid_manifest` |
| `trigger` | yes | `button` (an upgrade request) or `automatic` |
| `target_version` | for `button` | The version the request asks for |
| `running.attestations` | yes | Every statement of the release-manifest predicate type on the **running** digest that `cosign` verified |
| `candidate.version` | yes | The version of the tag the candidate digest was resolved from |
| `candidate.attestations` | yes | The same, for the candidate digest |
| `candidate.withdrawals` | yes | Every verified statement of the release-withdrawal predicate type on the candidate digest. An empty list when there is none |

Each statement is `{"predicate": {…}, "certificate": "…"}`: the predicate
as signed, and the signing certificate as the base64 DER a Sigstore bundle
holds in `verificationMaterial.certificate.rawBytes`. Pass every statement
found, not the first: a digest with two manifests is refused, and the
command can only refuse what it is shown.

### Limits

| What | Most | Past it |
| --- | --- | --- |
| Standard input | 4 MiB (4194304 bytes) | exit `2`, `input_too_large`. The command stops reading there |
| `running.attestations`, `candidate.attestations`, `candidate.withdrawals` | 1000 entries each | exit `2`, `invalid_input` |
| `candidates` (`reach`) | 10000 entries | exit `2`, `invalid_input` |
| A certificate | 32768 bytes of base64 | the statement does not count, and is listed under `ignored` |

A real input is tens of kilobytes: one manifest per digest and a handful of
withdrawals.

Nothing else is taken from the app. In particular there are no
acknowledgements: the System page asks for a tick per operator action
before it lets the button be pressed, and the press is the
acknowledgement.

### When a certificate passes

The command reads these of
[Fulcio's extensions](https://github.com/sigstore/fulcio/blob/main/docs/oid-info.md)
from the certificate. It passes when all of these hold:

| Extension | Must be |
| --- | --- |
| Issuer V2 (`1.3.6.1.4.1.57264.1.8`) | `https://token.actions.githubusercontent.com`, GitHub Actions' |
| Issuer (`1.3.6.1.4.1.57264.1.1`, the older form) | The same, when the certificate has it. It may be absent |
| Runner Environment (`1.3.6.1.4.1.57264.1.11`) | `github-hosted` |
| Source Repository URI (`1.3.6.1.4.1.57264.1.12`) | `https://github.com/` and `settings.repository`, compared without regard to case |
| Source Repository Ref (`1.3.6.1.4.1.57264.1.14`) | `refs/tags/vX.Y.Z`. For the running image, `refs/tags/vX.Y.Z-rc.N` too |
| Build Signer URI (`1.3.6.1.4.1.57264.1.9`) | That repository's `.github/workflows/release.yml` for a manifest, or `.github/workflows/withdraw-release.yml` for a withdrawal, at that same ref |
| Deployment Environment (`1.3.6.1.4.1.57264.1.23`) | `release` |

A certificate with one of them missing (but for the older Issuer), or held
twice, does not pass. Nor does one whose value is not the text Fulcio
writes: a DER UTF8String for every extension above but the older Issuer,
which is raw text. Nor does one followed by any byte after the end of its
DER: the `certificate` is one certificate and nothing more.

### The rules

Each is checked on its own, and none relies on another having passed.

1. **The running image** carries exactly one manifest whose certificate
   passes, with `schema` `1` and the version of its certificate's tag. None
   is `running_not_signed`; two or more, identical or not, is
   `multiple_manifests`.
2. **The candidate** is a final version (`prerelease`) and carries exactly
   one manifest whose certificate passes on a final tag (`not_signed`,
   `multiple_manifests`), with `schema` `1`. The manifest's version, the
   certificate's tag and `candidate.version` are one version
   (`manifest_mismatch`).
3. **`requires.policy`** above the command's `policy_level` is
   `policy_too_old`
   ([Changing the manifest format](#changing-the-manifest-format)). It is
   read before the rest of the manifest, so a manifest a later policy
   reshaped is "too old" and not "malformed".
4. **The order of versions.** The same version is `already_running`, a
   lower one `downgrade`, another major `major_upgrade`, more than one
   minor ahead `skipped_minor`. What is left is a later patch of the running
   minor, or any release of the next minor.
5. **A running release candidate** goes to the final release of its own
   version (`1.19.0-rc.2` to `1.19.0`), by the button only. Anything else is
   `prerelease`.
6. **The button.** `target_version` is `candidate.version`
   (`target_mismatch`). Pending operator actions never refuse the button:
   they are returned.
7. **A withdrawal** counts when its certificate passes and the tag of its
   certificate is the candidate's version. What the statement itself says
   does not change that. With scope `auto_apply` and a `version` that is
   exactly that version, it refuses the automatic trigger (`withdrawn`) and
   lets the button through with the withdrawal's reason among the
   `warnings`. With any scope the release does not know, or a `version`
   that is missing or is not exactly that version, it refuses both
   triggers. A withdrawal whose certificate does not pass, or is tagged for
   another version, changes nothing and is listed under `ignored` with why.
8. **Automatic application.** `settings.auto_patches` is true
   (`auto_patches_off`). The candidate is a later patch of the running
   minor (`not_a_patch`). Its manifest is a security fix and has an
   `auto_apply` whose `from` holds the running version
   (`not_auto_applicable`). No operator action is pending
   (`operator_action_required`). `now` is not before `released_at`
   (`clock_before_release`). Then the timing: before `not_before` plus the
   spread offset, or outside the maintenance window, the answer is `wait`
   with `retry_at`: the first whole second, rounded up, at which all of
   them hold. Asked again with `now` set to `retry_at` and nothing else
   changed, the command does not answer `wait`.

Pending operator actions are the manifest's entries with `since` above the
running version and not above the candidate. `rollback_to` and
`auto_apply.from` are Elixir version requirements, matched without
pre-releases. One that does not parse is read as absent, with a warning: no
automatic way back, and never unattended. A manifest of the wrong shape is
`invalid_manifest`.

Before `apply` is answered the command checks once more, from the facts
alone, what must hold for it: a forward step the rules allow and no
withdrawal it does not understand; and for the automatic trigger every
condition of rule 8, the timing included. A failure there is `other`.

### `decide`: the output

```json
{
  "version": 1,
  "policy_level": 1,
  "decision": "apply",
  "reason": null,
  "detail": "1.19.1 may be applied over 1.19.0.",
  "from_version": "1.19.0",
  "to_version": "1.19.1",
  "operator_actions": [],
  "rollback_to_covers_running": true,
  "security_fix": true,
  "notes_url": "https://github.com/The-Verscienta/kiln_cms/releases/tag/v1.19.1",
  "warnings": [],
  "ignored": [],
  "retry_at": null
}
```

| Key | Meaning |
| --- | --- |
| `decision` | `apply`, `refuse` or `wait` |
| `reason` | A name from the table below; `null` for `apply` |
| `detail` | One sentence in English, for the updater's log |
| `from_version` | The running version, from its signed manifest; `null` when the running image is not a signed release |
| `to_version` | `candidate.version` |
| `operator_actions` | The pending entries, `{"since": …, "summary": …}`. Empty until the candidate's manifest has been read |
| `rollback_to_covers_running` | Whether the candidate's `rollback_to` holds the running version. `false` when there is none. An updater may swap the image back after a failed upgrade only when this is true, or when the new image failed before any migration ran, which is the updater's own finding |
| `security_fix` | The manifest's `security.fix`; `null` until the candidate's manifest has been read |
| `notes_url` | The manifest's, when it is an `https` address; else `null` |
| `warnings` | Sentences an admin should see: a withdrawal the button overrode, a range that did not parse |
| `ignored` | Statements that did not count: `{"kind": "manifest" or "withdrawal", "of": "running" or "candidate", "index": position in the input list, "why": …}` |
| `retry_at` | For `wait`, the UTC time to ask again, a whole second (`2027-01-06T21:30:00Z`); else `null` |

Text that comes from a manifest or a withdrawal (an operator action's
`summary`, a withdrawal's reason inside `detail` and `warnings`) is cut to
300 characters and made one plain line: control characters (C0, DEL and
C1), the line and paragraph separators U+2028 and U+2029, and the
characters that change the direction of the text around them (U+061C,
U+200E, U+200F, U+202A to U+202E, U+2066 to U+2069) are each replaced by a
space. A `notes_url` that holds one is left out.

### `reach`

What a site could move to, for a page that offers the choice. The input has
`version`, `settings.repository`, `running.attestations` as for `decide`,
and `candidates`: a list of version strings from anywhere (the release
feed, the registry's tags). Nothing in the list is verified, and `decide`
still judges the one chosen.

```json
{
  "version": 1,
  "policy_level": 1,
  "reason": null,
  "detail": "What is in reach of 1.19.0.",
  "running_version": "1.19.0",
  "patch": "1.19.2",
  "minor": "1.20.1",
  "beyond": "2.0.0",
  "rc_final": null,
  "ignored": []
}
```

`patch` is the newest later patch of the running minor, `minor` the newest
release of the next minor, and `beyond` the newest release that is out of
reach in one step (two minors ahead, or another major). `rc_final` is the
final release of a running release candidate, which has no `patch` or
`minor`. Each is `null` when there is none. Pre-releases, lower versions
and entries that are not versions are skipped. An entry may have one
leading `v`, as a tag does; `vv1.19.1` is not a version. When the running image is
not a signed release, `reason` says so (`running_not_signed`,
`multiple_manifests`, `invalid_manifest` or `manifest_mismatch`), the exit
code is `3` and the rest is `null`.

### Reasons

Each is also a `reason` an
[upgrade report](api.md#report-what-happened) stores.

| `reason` | Decision | Meaning |
| --- | --- | --- |
| `running_not_signed` | refuse | The running image carries no manifest signed by the trusted repository's release workflow. The site is not upgradable this way |
| `not_signed` | refuse | The candidate carries none |
| `multiple_manifests` | refuse | A digest carries more than one such manifest |
| `invalid_manifest` | refuse | A manifest is not `schema` `1`, or not the shape the policy reads |
| `manifest_mismatch` | refuse | The manifest, the tag of its certificate and the version asked for are not one version |
| `policy_too_old` | refuse | The release needs a newer policy than the running image carries |
| `already_running` | refuse | The site runs the candidate |
| `downgrade` | refuse | The candidate is older |
| `prerelease` | refuse | The candidate is a pre-release, or the running image is a release candidate and this is not the button for its own final release |
| `major_upgrade` | refuse | Another major version |
| `skipped_minor` | refuse | More than one minor ahead |
| `target_mismatch` | refuse | The button asked for another version |
| `withdrawn` | refuse | A signed withdrawal: for the automatic trigger, or for both when its scope is unknown or its `version` is not the one its certificate was tagged for |
| `auto_patches_off` | refuse | Automatic patches are off |
| `not_a_patch` | refuse | Automatic, and not a later patch of the running minor |
| `not_auto_applicable` | refuse | Automatic, and the manifest is no security fix, has no `auto_apply`, or its range does not hold the running version |
| `operator_action_required` | refuse | Automatic, and an operator action is pending |
| `clock_before_release` | refuse | Automatic, and `now` is before `released_at`: the host's clock is wrong |
| `delay_not_elapsed` | wait | `not_before` plus the site's offset has not passed |
| `outside_maintenance_window` | wait | The delay has passed and the window is closed |
| `other` | refuse | A last check before `apply` did not hold. It should never be seen |

### What is frozen

These hold for every release that carries the command, because an older
release's copy reads a newer release's manifest:

- the two commands, the input and output keys above, the exit codes and
  the [limits](#limits). Keys are added, never removed, renamed or retyped;
- exit `0` with an `apply` object is the only answer that applies;
- `requires.policy`, and that every other unknown manifest field is ignored;
- a withdrawal with an unknown `scope`, or with a `version` that is not its
  certificate's tag, refuses both triggers. A new scope therefore stops a
  release everywhere on older sites, which is the careful reading;
- a version requirement that does not parse is read as absent;
- the conditions a certificate must meet.

The rules themselves can be tightened in a later release, and loosened only
for sites that already run it.

## Patch releases and backports

[`.github/SECURITY.md`](https://github.com/The-Verscienta/kiln_cms/blob/main/.github/SECURITY.md#supported-versions)
sets the policy: the latest minor gets every fix, and the previous minor gets
security fixes for 90 days from the release date of the minor that replaced
it. The window applies within a major, from 1.0.0 on: `0.x` gets nothing
after 1.0.0's release date, so there is no `0.12.x` backport once 1.0.0 is
out. There are no long-lived maintenance branches. Each patch is cut from a
short-lived branch off the line's newest tag, and the branch is deleted
afterwards. v0.9.1 was the first patch cut this way.

**A patch carries no contract-phase migration.** No drop, rename, retype
or `NOT NULL`, whether or not it is marked `kiln:contract-ok`
([ADR 0121](decisions/0121-a-running-kiln-only-asks-for-an-upgrade-and-an-updater-outside-it-verifies-the-signed-release-and-swaps-the-image.md)). A patch is the release an
updater may apply unattended and undo by putting the previous image back,
and the previous patch must still run on the database afterwards. `mix
kiln.migrations.check --patch-release` compares the tree with the previous
patch's tag and fails on one; the release workflow runs it before anything
is published. A fix that needs a contract step ships its expand half in the
patch and the contract in the next minor.

**When `main` will do.** A patch carries fixes only. If everything on `main`
since the line's newest tag is a fix, cut the patch from `main` as in
[Cutting a release](#cutting-a-release) and stop here. Otherwise, and always
for the previous minor, use a branch:

1. **Fix it on `main` first**, through a normal PR with its changelog entry.
   A backport is a copy of a fix that has already been reviewed, never the
   first place it lands. The exception is a security fix, which stays private
   until its release is ready: start at [Security releases](#security-releases)
   instead.

2. **Branch from the line's newest tag.** Name the branch after the version
   you are cutting:

   ```bash
   git fetch --tags origin
   git checkout -b release/v1.0.3 v1.0.2
   git cherry-pick -x <fix commit>        # -m 1 if it is a merge commit
   ```

   `-x` records the source commit in the message. Expect conflicts in
   `CHANGELOG.md` and `docs/changelog/unreleased.md` only: take the tag's
   version of each, then add just this patch's entries and long-form blocks.

   A tag's workflows run from the tag's own files. If the line's tag has no
   `.github/workflows/dependency-audit.yml`, its `release.yml` publishes
   without an audit, and its actions aren't pinned to commits, which GitHub
   refuses to run once the repository requires pinned actions. Cherry-pick
   those changes from `main` as well, before the fix. They can conflict where
   a workflow changed since the tag; what matters is that every `uses:` is
   pinned and that `release.yml` has its audit:

   ```bash
   git log --oneline --reverse --no-merges -E --grep '\(#(3908|3910|3911)\)' origin/main
   ```

3. **Get CI on the exact tree.** `ci.yml` runs on pushes to `main` and on pull
   requests to any base, so push a base branch at the tag and open the release
   branch as a PR against it. Title it "don't merge": it exists only for the
   CI run.

   ```bash
   git push origin v1.0.2:refs/heads/release/v1.0.x
   git push -u origin release/v1.0.3
   gh pr create --base release/v1.0.x --title "v1.0.3 (CI only, don't merge)" --body "…"
   ```

4. **Cut it on the branch**: steps 2 to 4 of
   [Cutting a release](#cutting-a-release), with a `## [1.0.3]` section,
   `--condense`, the `mix.exs` and API spec bump, and the two manifest
   commands that end step 4. A security patch that asks nothing of the
   operator may declare `auto_apply`
   ([The release manifest](#the-release-manifest)). For a patch on the
   previous minor, leave the deploy templates and the README's version line
   alone: they follow the latest line, and `main` owns them.

5. **Audit the branch, then tag it and push only the tag.** Push the branch
   first, so the audit reads the commit you are about to tag, and wait for
   green as in step 1 of [Cutting a release](#cutting-a-release):

   ```bash
   gh workflow run dependency-audit-nightly.yml --ref release/v1.0.3 -f scope=shipped
   ```

   ```bash
   git tag v1.0.3
   git push origin v1.0.3
   ```

   `release.yml` publishes the image as `1.0.3`. `latest` and the major tag
   `1` move only if this is the highest final release overall (for `latest`)
   or on its major (for `1`), so `1.0.3` pushed after `1.1.0` moves neither.
   The run log's "Decide which floating tags move" step says why.
   `scripts/release/floating_tags.sh` makes the call, and
   `test/scripts/release_floating_tags_test.exs` covers it.

6. **Publish the GitHub release without making it "latest"** if a newer line
   exists:

   ```bash
   gh release create v1.0.3 --latest=false --title "v1.0.3" --notes "…"
   ```

   Say `--latest=false` explicitly. The releases API's default for a new
   release is to make it latest, and `gh`'s own default is an automatic choice
   that weighs creation date as well as version. Neither is safe to rely on
   for an older line. Every deployed instance's update page (`Kiln.Updates`) asks
   `releases/latest`, so a 1.1 instance would compare itself against `1.0.3`,
   read itself as ahead, and report "up to date" while a `1.1.x` patch
   existed. If that happens, run `gh release edit v1.1.1 --latest` on the
   highest release.

   Its notes reach kilncms.dev only once they are on `main`: after step 7,
   run "Publish release notes" from the Actions tab with `v1.0.3` as the
   version.

7. **Merge the branch back into `main` with a merge commit.** Open
   `release/v1.0.3 → main` and merge it with **Create a merge commit**, never
   squash or rebase. `mix kiln.update` refuses to move a pin to a release
   that is missing commits the pin already has (it reads them as local
   patches to the core). The cherry-picked commit has its own SHA, so until
   the patch's tag is an ancestor of the newer release, a site on `v1.0.3` is
   refused an update to `1.1.x`. On the merge-back, move the patch's changelog
   entries into a `## [1.0.3]` section below the newer releases.

   If the latest minor needs the same fix as a patch and `main` is not
   releasable, cut `release/v1.1.1` from `v1.1.0` in the same way, and merge
   `release/v1.0.3` into it **before** you tag `v1.1.1`. Then merge
   `release/v1.1.1` back into `main`. `v1.0.3` is then an ancestor of
   `v1.1.1`, and a site on `v1.0.3` can move straight to it.

8. **Delete the branches**, `release/v1.0.3` and the CI base
   `release/v1.0.x`. The tag keeps the history reachable.

**A security fix** also needs an advisory with versions for each line, published
in a set order: see [Security releases](#security-releases).

**What `mix kiln.update` does with a patch tag.** A plain update targets the
highest final release, not the newest tag and not the newest on the pin's own
line. A project pinned at `v1.0.2` after `v1.1.1` and `v1.0.3` exist is
offered `v1.1.1`. A minor move needs no flag, and the Breaking and Upgrade
notes print for every release in between. To take the backport and stay on
the line:

```bash
mix kiln.update --to v1.0.3
```

A pin at `v1.0.3` is refused a move to `v1.1.0`, if `v1.1.0` was released
before the fix: it does not have the fix, and the task reports the patch's
commits as ones the target is missing. Move to the `1.1.x` patch that has
the fix instead. `--force` skips the check, but only use it if the release
notes say `1.1` was never affected.

## Security releases

A security fix must not be readable before operators can install it. A public
pull request is enough to work out the flaw and attack sites that have no
release to move to. So a fix is built and reviewed in the advisory's private
fork, the whole release is prepared there and on your machine, and everything
becomes public in one sitting: the fix, the release, the advisory and the
notice.

You need admin rights on the repository. Below, `GHSA-xxxx-xxxx-xxxx` is the
advisory's id and the version numbers are examples.

1. **Draft the advisory.** For a private report, accept it: it becomes the
   draft. Otherwise open one under Security → Advisories → **New draft
   security advisory**. Keep the analysis, the severity, the affected range
   and the reproduction there. No public issue, branch, pull request, commit
   or discussion mentions any of it. Add whoever helps with the fix as a
   collaborator on the advisory, which also gives them the fork. If the flaw
   warrants a CVE, request it from the draft now, because GitHub reviews the
   request first.

   Find out now which [supported lines](#patch-releases-and-backports) are
   affected. Each one needs its own patch.

2. **Create the private fork and push to it through a named remote.**

   ```bash
   gh api -X POST repos/The-Verscienta/kiln_cms/security-advisories/GHSA-xxxx-xxxx-xxxx/forks \
     --jq '.full_name, .ssh_url'
   git remote add ghsa <the ssh_url it printed>
   git fetch origin
   git checkout --no-track -b fix/<plain-name> origin/main
   git push -u ghsa fix/<plain-name>
   ```

   GitHub creates the fork in the background, so the first push can fail for
   a few minutes. Always name the remote, and check it before every push:
   `git remote -v`, `git status -sb`. `-u` makes the fork the branch's
   upstream, but `git push origin …` still publishes it. Push to the remote's
   name, not to its URL: local hooks can then tell what the fork already has.

   If you lose the fork's name, the advisory has it:

   ```bash
   gh api repos/The-Verscienta/kiln_cms/security-advisories/GHSA-xxxx-xxxx-xxxx \
     --jq '.state, .private_fork.full_name'
   ```

3. **Write it as if every commit were already public.** The commits you make
   here are the ones that reach `main`. Until the window in step 7 opens,
   nothing outside the advisory and its fork says what the change is for. In
   branch names, commit messages, pull request titles, test names and code
   comments:

   - say plainly what the code does after the change;
   - leave out the advisory's id, words like "vulnerability" or "exploit",
     and how to reproduce the flaw;
   - don't invent another reason for the change. If the plain description
     gives too much away, say less.

   The regression test belongs in the fix. Name it after the behaviour it
   checks.

4. **Review and test in the fork.** Open the pull request there, naming the
   repository so that `gh` can't pick the public one:

   ```bash
   gh pr create --repo <the fork's full name> --base main --head fix/<plain-name>
   ```

   **No CI runs in a private fork**, so run what you can of it by hand:

   ```bash
   mix precommit
   mix dialyzer
   mix test --only table_lock
   mix kiln.search.check
   npm test --prefix assets
   mix kiln.assets.budget --only public
   mix gettext.extract --merge && git diff --exit-code -- priv/gettext
   mix docs --warnings-as-errors
   mix kiln.api.specs --check
   mix kiln.migrations.check --base origin/main
   KILN_STRICT_TEST=1 MIX_ENV=test MIX_BUILD_ROOT=_build_strict MIX_TEST_PARTITION=strict mix ash.codegen --check
   KILN_STRICT_TEST=1 MIX_ENV=test MIX_BUILD_ROOT=_build_strict MIX_TEST_PARTITION=strict mix test
   ```

   Then run the jobs in
   [`ci.yml`](https://github.com/The-Verscienta/kiln_cms/blob/main/.github/workflows/ci.yml)
   that cover what you touched: the Playwright specs for a UI change, the
   SDK's and the clients' own suites, the ML leg for semantic search. For a
   schema change, run the `overlay_drift` job's steps in a separate clone,
   because they overwrite `config/project.exs` and files in `priv/`.

   Whatever you miss here fails in public, in step 7.

5. **Prepare the whole release before anything is public.** Keep these
   branches on your machine or in the fork:

   - **The combined fix branch**, `fix/<combined-name>`. Fixes that are
     ready together ship together. Merge each fix branch, and current
     `origin/main`, into one branch. Its name becomes public, so step 3
     applies to it. If one fix was built on another, merge both heads, then
     check that none was left out: `git merge-base --is-ancestor <head> <combined
     branch>` must succeed for each. Private branches can't see each other's
     migration and ADR numbers, or those `main` has taken since: renumber
     ADRs and regenerate migrations when you combine. Run step 4 again on the
     result.
   - **The release branch**, `release/vX.Y.Z`: steps 2 to 4 of
     [Cutting a release](#cutting-a-release). The changelog gets a
     `### Security` heading with the advisory's id, because the
     [release manifest](#the-release-manifest) reads both from the tagged
     tree. Add the Upgrade notes. What it starts from decides how step 7
     goes:
     - **If `main` is releasable** (everything on it since the last tag may
       ship in this release), branch from the combined fix branch.
     - **If `main` holds more than that**, branch from the latest line's
       newest tag and cherry-pick the fix, as in
       [Patch releases and backports](#patch-releases-and-backports).
       Tagging `main` would ship every feature on it as a patch.
   - **A backport for each other affected line** still supported: step 8.
   - **The advisory's public text**: step 6.
   - **The GitHub release notes** for each version.

   Run the checks from step 1 of [Cutting a release](#cutting-a-release)
   that work without publishing: the upgrade rehearsal with
   `CANDIDATE_REF=<release branch>`, and
   `scripts/ci/audit_dependencies.sh --shipped`.

6. **Scrub the advisory.** The draft holds your analysis, and publishing it
   shows the description to everyone. Keep a private copy, then rewrite it
   to say only what an operator needs: what is affected and under which
   configuration, which versions, what to do, and a workaround if there is
   one. Leave out file paths, commits, the reproduction and any other flaw
   you came across. Read through the comments too: GitHub's API can show
   some of an advisory's comments once it is published.

   Set the affected and patched versions for each line, as in
   [The security notice](#the-security-notice), and credit the reporter as
   they asked. If you agreed a publication date with them, tell them when the
   window is.

7. **Publish in one window.** Allow about two hours without interruption,
   most of it waiting for CI and the image. Don't open the window on a red
   dependency audit or while CI is red on `main`. Fetch first: if
   `origin/main` has moved, merge it into the combined fix branch, bring the
   release branch up to date, and test again.

   1. **Open the public pull request into `main`.** If `main` is releasable,
      that is the release branch, which already contains the fix:

      ```bash
      git push origin release/vX.Y.Z
      gh pr create --repo The-Verscienta/kiln_cms --base main --head release/vX.Y.Z
      ```

      Fix and release in one pull request keep the window short. Sending the
      fix ahead in its own adds a full CI run while it is public.

      If the release branch was cut from a tag, open `fix/<combined-name>`
      into `main` instead, and the release branch as a CI-only pull request
      against a base at the line's newest tag (step 3 of
      [Patch releases and backports](#patch-releases-and-backports)).

      Either way, open the backports' CI-only pull requests at the same
      moment (step 8). Wait for **every** check to finish green, not only
      the required one: the browser tests, the image build and the
      dependency audit don't block the merge button. Then merge the pull
      request into `main` with **Create a merge commit**, so that the commits
      your backports name are the ones on `main`.

      **Don't use the advisory's own merge button.** No CI has run on the
      fork, and GitHub documents that this merge doesn't enforce the
      branch's protection rules, so it could put an untested fix on `main`.
   2. **Tag the release.** The commit to tag is the merge commit on `main`,
      once CI on `main` is green, or the head of the release branch if that
      was cut from a tag. Tag nothing until every backport is green too,
      with a green `shipped` audit, and is part of that commit:

      ```bash
      git fetch origin
      git merge-base --is-ancestor release/v1.0.3 <commit to tag>   # per backport
      ```

      After this tag a backport can't change any more. Run the `shipped`
      audit on the commit itself (step 5 of
      [Cutting a release](#cutting-a-release)), but use these commands
      instead of that step's, whose `--tags` would push every tag you have
      locally:

      ```bash
      git tag vX.Y.Z <commit to tag>
      git push origin vX.Y.Z
      ```

      Then follow step 6 there: approve the run, verify the image, and check
      that a stranger can pull it.
   3. **Tag the backports** the same way, each at its own branch's head, and
      wait for their images.
   4. **Close the fork's pull requests, then publish the advisory.** Expect
      GitHub to refuse while one is open. Publishing deletes the fork, so
      check first that everything in it is on `main`, in a tag or in a local
      branch.

      ```bash
      gh pr list --repo <the fork's full name>
      gh pr close <number> --repo <the fork's full name>
      ```

      Then choose **Publish advisory** on its page.
   5. **Publish the GitHub releases**, with `--latest=false` for an older
      line. This posts the notice. If a release went out before the
      advisory, run "Publish security page" from the Actions tab.
   6. **Check what an operator sees:** the notice at
      `kilncms.dev/security-notices/<ghsa-id>` (the id in lowercase), the
      [feed](https://kilncms.dev/security-notices/feed.xml), and the affected
      range on the advisory.
   7. **Tidy up.** Merge a release branch that was cut from a tag back into
      `main`, then run "Publish release notes" for it (steps 6 and 7 of
      [Patch releases and backports](#patch-releases-and-backports)). Run it
      for each backport as well. Delete the public branches and
      `git remote remove ghsa`.

   **Never bypass a red check.** Hold the release: no merge while the pull
   request is red, and no tag while `main` or the release branch is. Fix it
   in the window. If you can't, and the fix is already merged, revert it on
   `main` through a pull request. Neither closing nor reverting makes the
   change unread, so go on with step 9.

   To land a reverted fix again, revert the revert and put the correction on
   top. Merging the old branch a second time changes nothing, because its
   commits are already on `main`. Check that the regression test is in the
   tree, not only that the commits are ancestors.

8. **Backport to the previous minor** while its 90 days run. Follow steps 2
   to 8 of [Patch releases and backports](#patch-releases-and-backports),
   with these differences:

   - Cherry-pick from the combined fix branch and cut the release (steps 2
     and 4) before the window. Test it as in step 4 above. Push neither the
     branch nor the `release/v1.0.x` base to `origin` until step 7.1: a patch
     on an older line tells a reader what it is.
   - Merge the backport's branch into the release branch before you tag the
     newer version. Otherwise a site on the backport is refused the update
     to it. The backport then reaches `main` with the release, so it needs no
     merge back of its own. If it changes in the window, merge it again, and
     let CI pass again, before that tag.
   - If you can't finish a backport the same day, publish without it. Decide
     that before you tag the newer version, and take the backport's merge and
     its changelog section out of the release first. Say so in the advisory:
     leave that line's affected range open, name no patched version for it,
     and give the workaround. When the patch ships, update both. A site on it
     can move only to a newer-line patch that contains it, so merge it into
     the next one.

9. **If it gets out early**, stop waiting. That means a public issue or post,
   a branch pushed to `origin`, a fix that is public with no release behind
   it, or signs that someone is using the flaw. Deleting the branch or the
   issue doesn't undo it.

   1. **Save the fork's work**, because publishing deletes the fork: run
      `git fetch ghsa` and make a local branch of everything you still need.
   2. Scrub the advisory (step 6), with the workaround and an open affected
      range, close the fork's pull requests, and publish it.
   3. Run "Publish security page" from the Actions tab, so that sites are
      told.
   4. Ship the release as fast as CI allows, then add the patched versions
      to the advisory, close its affected ranges and run the workflow again.

### The security notice

Fill in the private advisory's affected and patched versions per line (`>=
1.0.0, < 1.0.3` and `1.0.3`; `>= 1.1.0, < 1.1.1` and `1.1.1`), and publish it
before you publish the GitHub release. Deployed instances decide from the
affected range alone; `patched_versions` is display text ("fixed in 1.0.3").
So the affected range must end before each fixed release, or instances already
on the fix read as covered ([Security notices for
Kiln](security-posture.md#security-notices-for-kiln)). Publishing a release
runs `.github/workflows/publish-security.yml`, which turns every published
advisory into a notice at `kilncms.dev/security-notices/<ghsa-id>`, lists it
on `/security`, and puts it in the notices feed (#1873). An advisory published
after the release reaches the site on the workflow's daily run, or straight
away from "Publish security page" in the Actions tab. The workflow never
unpublishes a notice: withdraw a withdrawn advisory's notice in the editor
too.

The script writes a structured `affected` field — a per-package range list, so
a notice naming several packages keeps each package paired with its own range
— alongside the joined `package`/`affected_versions` strings. **The type on
kilncms.dev needs a custom field named `affected` of type JSON** (label
"Affected packages"). `affected` is the one optional field: without it the
script writes every notice and the policy page without that field and logs a
`note` saying to add it (#3613). Every other field is required: the
`check_type` guard prints the full expected field list and `System.halt(1)`s
before writing anything if one is missing or has the wrong type, and so does an
`affected` field of the wrong type. Add it in `/editor/types` on the type named `security_notice` (or whatever
`KILN_SECURITY_TYPE` is set to); the field is nullable and additive, so it
changes nothing for notices already published. Plugin health reads it to
match each plugin against its own range
([Installed plugins](security-posture.md#installed-plugins)); the check on
Kiln itself still reads the joined string.

CI runs the script with `--dry-run` to prove `SECURITY.md` still renders. A
dry run whose GitHub advisory API can't be reached, answers 5xx, or refuses
with a 403 or 429 (a rate limit) prints a `::notice::` and renders the page
with no notices, so a GitHub outage doesn't fail CI. A real publish fails on
the same answers instead of rebuilding the page without its notices.

## Updating a project to a release

From inside the project's pinned Kiln checkout — `kiln/upstream`, `upstream/`,
wherever that project puts it (see
[`projects/README.md`](https://github.com/The-Verscienta/kiln_cms/blob/main/projects/README.md)
for the overlay layout). The task refuses to run outside a Kiln checkout, so
pointing it at the project repo itself is an error, not a wrong answer:

```bash
cd <your kiln checkout>
mix kiln.update --check     # what's new, new migrations, upgrade notes
mix kiln.update             # move the pin to the newest release
```

Then commit the moved pin, rebuild the image, and redeploy. Migrations run on
boot (see the `CMD` in the [`Dockerfile`](https://github.com/The-Verscienta/kiln_cms/blob/main/Dockerfile)), so deploying applies
them. When the report listed any, the boot takes a database backup into
`BACKUP_DIR` first and pins it until they succeed, and a backup that fails
stops the boot before any migration runs
([The backup before migrations](deploy.md#the-backup-before-migrations)).
That backup is only as safe as `BACKUP_DIR`: on a container's own disk it is
lost at the next restart. If yours isn't on a volume, or you set
`BACKUP_BEFORE_MIGRATE=false`, **take a backup first** (`scripts/backup.sh`,
or your platform's database snapshot).

Useful flags: `--to vX.Y.Z` to land on a specific release rather than the
newest, `--pre` to let a release candidate count as the newest, `--ref main`
to deliberately track bleeding edge, `--allow-major` after
reading the upgrade notes, and `--check --exit-code` to fail a CI job when a
project has drifted behind upstream.

### Re-render published content after an upgrade

A release that changes what firing produces (new markup on the `web`
surface, a new key in `json_ld`) reaches a published document only when it is
next published, edited or re-fired; reading it does not re-fire it. The
release's upgrade notes say when a re-fire is worth running
([ADR 0060](decisions/0060-an-artifact-change-bumps-format-version-only-when-every-existing-document-needs-it.md)
says when a release bumps `format_version` instead;
[ADR 0114](decisions/0114-the-artifact-validator-is-a-digest-of-the-body-served-and-a-notifying-sweep-announces-only-to-delivery.md)
says why a re-render is announced the way it is). To re-fire every
published document on every site at once, or on one site:

1. **Wait until every node runs the new release.** A firing job picked up by
   a node still on the old release writes the old markup again.
2. **Decide who has to be told.** A fired artifact's `ETag` is a digest of
   the body it serves, so a CDN, browser or app that revalidates with
   `If-None-Match` gets the new body on its next revalidation, whether or not
   anything is announced. A consumer that keeps its copy until a webhook says
   otherwise (a static build, an ISR page, a mirror fed by webhooks) does not
   hear about a plain re-fire. If you have one, add `notify: true` below.
   `/api/sync` mirrors need nothing: a delta reports every re-fired
   public document, announced or not, so the first deltas after a sweep
   carry most of the site. Tell a mirror's owner to expect that volume.
3. **With `notify: true`, check that the receivers can take the volume.** It
   sends one `<type>.updated` per published document to every endpoint
   subscribed to that event, with `"reason": "refire"` in `data`, and puts
   the same `updated` on the public change feed. Nothing else hears it:
   automation rules and federation do not run, and the CDN is purged once
   per site at the end rather than once per document (step 6). The deliveries
   share the `webhooks` queue (3 at a time per node) with your editors'
   publishes, which wait behind them. A receiver that answers `429` or `5xx`
   until a delivery runs out of retries counts toward auto-disable, and 10
   exhausted deliveries in a row turn the endpoint off
   ([Auto-disable](webhooks.md#auto-disable)). Run it off-peak, and tell the
   receivers' owners first.
4. **Start the sweep** on the running node:

   ```bash
   /app/bin/kiln_cms rpc "IO.inspect(KilnCMS.Firing.Sweep.run(notify: true))"
   ```

   It prints how many documents it queued, per type (`%{entry: …, page: …,
   post: …}`), and the node logs `Re-fire sweep enqueued <n> documents`. For
   a silent sweep, call `KilnCMS.Firing.Sweep.run()` instead.

   To re-render **one site** (a site whose overlay changed, or a re-run for
   one receiver), pass its org id:

   ```bash
   /app/bin/kiln_cms rpc 'IO.inspect(KilnCMS.Firing.Sweep.run_org("<org uuid>", notify: true))'
   ```

   To look up a site's org id by its slug:

   ```bash
   /app/bin/kiln_cms rpc '{:ok, org} = KilnCMS.Accounts.get_organization_by_slug("<slug>", authorize?: false); IO.puts(org.id)'
   ```

   In a checkout the same sweeps are `mix kiln.refire_all --notify` (or
   without the flag), with `--org <uuid>` or `--site <slug or custom domain>`
   for one site; don't run the `mix` task against production, because it
   boots a second node.
5. **Watch it drain** until this prints `0`:

   ```bash
   /app/bin/kiln_cms rpc "IO.inspect(KilnCMS.Firing.Sweep.pending())"
   ```

   It counts every pending `:firing` job, your editors' publishes included.
6. **The CDN is purged for you**, with `notify: true` and
   `KILN_CDN_PURGE_URL` set: once a site's sweep fires have all finished,
   that site gets one purge (`KilnCMS.Firing.SweepPurgeWorker`, checking
   every 30 seconds). The sweep queues a fire of its own for every published
   document, including one that already has a fire waiting (it inserts its
   jobs in bulk, which skips the check for duplicates), so the purge waits
   for a new body of each. It does not wait for other fires: an edit
   published during the sweep sends its own purge.

   It waits at most 6 hours. Past that it purges anyway, logs `Re-fire sweep
   of org … still has fires queued`, and keeps checking for up to 6 hours
   more, to purge once again when the remaining fires finish. If they
   outlast that too, it purges a last time, logs that it stops (`and no
   more`), and fires that finish later are served fresh only once their
   cached copies expire (300 seconds for a fired artifact) or the site's
   next publish purges. Both times are config (`config :kiln_cms,
   KilnCMS.Firing.Sweep, purge_poll_seconds: 30, purge_wait_seconds:
   21_600`; the second wait is as long as the first).

   A silent sweep purges nothing. To purge after one, or without
   `KILN_CDN_PURGE_URL`, purge the `kiln` surrogate key (every Kiln API
   response carries it) in your CDN's own console, or queue a purge of every
   site:

   ```bash
   /app/bin/kiln_cms rpc "Enum.each(KilnCMS.Accounts.list_org_ids(), &KilnCMS.CDN.purge_site/1)"
   ```

   The sweep never purges per document, which would empty the cache every few
   seconds for as long as it ran.

What can go wrong:

- **`--notfy : Unknown option. Did you mean --notify?`** from
  `mix kiln.refire_all`: the flag is misspelled. Nothing was queued.
- **`Pass --org or --site, not both`**, **`No site with id "…"`** or
  **`No site with slug or custom domain "…"`** from `mix kiln.refire_all`:
  `--org` takes the site's org id (a UUID, not its slug; other `kiln.*`
  tasks take a slug there), `--site` its slug or custom domain. Nothing was
  queued.
- **An endpoint shows as auto-disabled** after the sweep: its receiver
  refused 10 deliveries in a row, and gets nothing more until you tick
  **Active** on it again ([Auto-disable](webhooks.md#auto-disable)).
  Fix the receiver and turn the endpoint back on. Then, on the endpoint's
  row, **Redeliver failed** sends its failed deliveries since the time shown
  (an hour before the disable, by default) again: the newest per document,
  100 at a time, two seconds apart ([Recover after an
  auto-disable](webhooks.md#recover-after-an-auto-disable)). What was
  dispatched while the endpoint was off has no delivery row and cannot be
  redelivered: for that, run the sweep again for that site with
  `run_org(<org uuid>, notify: true)` (every endpoint of the site hears the
  round again), or have the receiver read `/api/sync`.
- **A receiver gets an `updated` with `"reason": "refire"` right after a
  `published`** for the same document. An editor published it while the
  sweep's job for it was still pending, and the publish's fire was merged
  into that job, so it was announced as a re-fire too. It is the same
  document; refetching it twice is harmless.
- **An `/api/sync` client receives a document whose `updated_at` did not
  move**: that is the re-render. Since #2584 a delta reports a document whose
  artifact was re-fired as an upsert with the new body; the edit time stays
  the edit time.
- **A change-feed client that reconnects mid-sweep** does not get the
  re-render events it missed: the resume replays edits only. Read
  `/api/sync` from the same id to catch up.

## Migrations: expand, migrate, contract

A rolling deploy runs two releases at once. The first new node migrates the
database on boot, and the old release's nodes keep serving against the
**new** schema until the load balancer has moved every request over. A
migration is only safe if the release before it keeps working against it.
From 1.0 every schema change follows this policy (#1716):

1. **Expand.** Add tables and columns. A new column is nullable or has a
   default, so the old release's inserts, which do not know it exists, still
   succeed. Keep the old table or column in place.
2. **Migrate.** Backfill in an Oban job or a release task, not in the
   migration. From this release on, the code writes both shapes (or the new
   one only) and reads the new one. The exception is a column the new
   release reads from its first request: its backfill may run inside the
   migration, batched and safe to rerun, because a later job would leave
   the new code reading an empty column until it ran
   (`20261215011047_backfill_form_submission_limit_email`, #3843). So may a
   rewrite that removes a credential from stored text, which should not wait
   for someone to run it (`20261227093012_mask_retraction_lost_excerpts`,
   #2795; `20261227160000_drop_quoted_requests_from_stored_errors`).
3. **Contract.** Drop, rename or tighten only in a **later** release, once no
   release that could still be running reads the old shape. That is at least
   the release after the one that stopped reading it.

The cases that come up:

- **Renaming a column or table** takes two releases: add the new one and
  backfill it (release N, which stops reading the old one), then drop the old
  one (release N+1). A plain `rename` is a drop as far as the old release is
  concerned.
- **Changing a column's type** is a rename in disguise. Add a column of the
  new type, backfill it, and drop the old one a release later.
- **`NOT NULL`** needs either a default, which Postgres 11+ applies without
  rewriting the table as long as the default is not volatile, or a backfill
  release first. Tighten a column to `null: false` in the release after the
  one whose code always sets it. The old release may still insert `NULL`
  until then.
- **Dropping a column** waits until the release that stopped reading it has
  shipped. Ash selects every attribute, so the old release breaks the moment
  the column is gone (`20260919191545_drop_webhook_plaintext_secret` is the
  example that prompted this policy). Remove the attribute from the resource
  in release N, then run `mix ash.codegen` for the drop in release N+1.
- **An index on a large table** is built concurrently. A plain
  `CREATE INDEX` takes a lock that blocks writes to the table for the whole
  build. In a resource, use `custom_indexes do index [...], concurrently: true
  end`. For the unique index behind an identity, run
  `mix ash.codegen <name> --concurrent-indexes`. Either way codegen puts the
  index in its own migration with `@disable_ddl_transaction true` and
  `@disable_migration_lock true`, because Postgres refuses
  `CREATE INDEX CONCURRENTLY` inside a transaction. An index on a table the
  same migration creates needs none of this.

  A concurrent build that fails or is cancelled leaves an `INVALID` index:
  Postgres keeps updating it on every write and never reads it, and a retry
  of the same migration fails on the name. List them with
  `SELECT indexrelid::regclass FROM pg_index WHERE NOT indisvalid;`, drop the
  one that belongs to the migration with `DROP INDEX CONCURRENTLY <name>;`,
  and run the migration again. The `custom_fields` GIN indexes (#2291) are an
  example: they are large on `entries`, so the build can take a while.
- **A custom field's stored shape** changes with a task rather than a
  migration: `mix kiln.fields.convert` moves a field's values into a new
  field ([field-conversion.md](field-conversion.md)), and
  `mix kiln.media.resnapshot --apply` rewrites stored media snapshots. Both
  write records in the trash as well as live ones, so a document restored
  after the contract release has the new shape (#2533). They read the live
  records and the trashed ones separately, and a record trashed or restored
  in between can be missed by both, so **run the task again right before
  the contract release**. Records already converted or current are not
  rewritten.
- **A queued job's args** are a contract too, and `mix kiln.migrations.check`
  cannot see them: a job written by one release is run by whichever release
  picks it up, possibly several releases later, since a queue is not drained
  by an upgrade. Expand and contract apply as for a column. **Expand:** the new release
  reads both shapes and writes the new one (release N). **Contract:** drop
  the old shape's reader no earlier than N+1 (#3445 removed the form mail
  and automation readers, whose shapes v1.11 and v1.12 stopped writing,
  #3888 the workflow and task mail ones, which v1.11 stopped writing, and
  #3045 the account mail one, `KilnCMS.Mail.DeliveryWorker`'s, which v1.11
  stopped writing too).
  When you remove one:
  - Give the old shape an explicit clause that ends the job visibly:
    `{:cancel, reason}` naming the release that wrote it. Never let it fall
    through to a catch-all that returns `:ok`, which would complete it with
    nothing done. A cancelled `mail` job is listed as a delivery failure on
    `/editor/mail`.
  - For a mail worker, pass `unsent: true` to `PrivateArgs.finishing/4` in
    that clause, and add a clause that cancels a job whose args hold
    `"unsent" => true` (#3888). The keys are dropped before Oban records the
    cancel, so a node lost in between has the job run again without them;
    the marker is what stops that run from completing it. It also lists the
    job on the site's `/editor/site-mail`.
  - Keep the removed keys in `KilnCMS.Jobs.PrivateArgs`'s registry if they
    hold private data: rows that carry them outlive the reader, and the
    scrub and the Sentry filter must still cover them. Drop them from the
    row in the cancelling clause (`PrivateArgs.finishing/4`).
  - Test that each worker cancels the old shape and does not complete it.
  - Write an Upgrade note for upgrading from a release that wrote the old
    shape. During a rolling deploy the old nodes keep queuing that shape, so
    draining the queue first is not enough on its own: the note names a
    release to step through (one that reads both shapes), or a
    stop-the-world deploy that drains the queue (no job of that worker in
    `available`, `scheduled`, `retryable` or `executing`) before the new
    release starts. Update the "Rolling back past …" section for the change
    below.

### The check

`mix kiln.migrations.check` runs on every pull request (the `build` job in
`ci.yml`). It reads each migration the PR **adds**, under
`priv/repo/migrations` and every overlay's `projects/*/priv/repo/migrations`,
and only its forward direction (`up`/`change`). The forward direction
includes every function of the migration module that `up`/`change` reaches,
whether called directly, through another function or through a capture
(`execute(&add_fkey/0)`), so a `drop table` moved into a `defp` is judged
and reported at the `defp`. SQL passed to `repo().query!` or
`Ecto.Adapters.SQL.query!` is read like `execute`'s, inside an `execute`
closure too. It fails on:

| Flagged | Why |
|---|---|
| `drop table`, `rename table` (or a column) | the old release still reads the table or column |
| `remove :col` | the old release still selects the column |
| `modify` that changes the type | the old release reads the old type. The previous type comes from `from:` or the migration history. If it is unknown, the change is flagged too. |
| `modify ... null: false`, or `add ... null: false` without `default:` on an existing table | the old release may still write `NULL`, or omit the column |
| `execute` SQL containing `DROP TABLE/COLUMN/VIEW/SCHEMA/TYPE`, `RENAME`, `ALTER COLUMN ... TYPE` or `SET NOT NULL` | a heuristic that flags the statement for review. Dropping and re-creating a function or trigger is not flagged. |
| removing, renaming or retyping a column a `kiln_reporting_v1` view reads, without dropping both views of the pair first | Postgres refuses it while the views exist (see below). A `kiln:contract-ok` marker does not excuse it. |
| a non-concurrent index on a table listed in `Mix.Tasks.Kiln.Migrations.Check.large_tables/0` | the build blocks writes |
| `concurrently: true` without `@disable_ddl_transaction true` | the migration would fail at boot |
| forward code the check cannot read: SQL built at run time (`execute(sql)`, `"ALTER ..." <> x`, `execute_file`), a call into another module (an app module, `Oban.Migration`, `Code.eval_string`), `apply`, a function held in a variable, or `use`/`import` of a module other than `Ecto.Migration` | it could do any of the above unseen, so the check fails closed (#2736). Standard-library modules that never reach the database (`Enum`, `String`, `IO`, `Ecto.Query`, …) and the repo's data functions (`repo().update_all`) are fine. Interpolated SQL is read as before: the literal parts are judged, and the interpolated values are taken to be names. A module attribute (`execute(@backfill)`) or a function of the module that returns a literal is read through. |

To make a flagged statement readable, write it out: literal SQL, or the
migration DSL in `up`/`change` or a function of the migration module. When
it has to stay opaque (a backfill module, a library's own migration), excuse
it with a `kiln:contract-ok` marker as below, whose reason says what the
code changes. The marker also vouches that it touches no column the
reporting views read, which the check cannot see either.

The history is exempt. Only the diff against the base is judged, so
`mix kiln.migrations.check --all` over today's history reports what the
policy would have caught. On 0.12.0 that was 106 findings: 65 non-concurrent
indexes on large tables, 34 `SET NOT NULL`s (most of them the #336
multi-tenancy `org_id` backfill-then-tighten migrations), 4 dropped tables,
2 `NOT NULL` columns added without a default, and the dropped webhook
secret. Run it locally before pushing. It is stdlib-only, so it runs in a
checkout with no `deps/`:

```bash
mix kiln.migrations.check                  # vs origin/main
mix kiln.migrations.check --base v0.12.0   # vs another ref
```

**When the contract step is the point**, say so in the migration, on the
line above the statement (or at the end of its first line):

```elixir
# kiln:contract-ok since v0.12.0 — 0.12.0 stopped reading webhook_endpoints.secret
alter table(:webhook_endpoints) do
  remove :secret
end
```

The version names the **shipped** release that stopped reading the old
shape, so it may not be newer than the version in `mix.exs`. The reason is
required, and `--` works in place of the em dash. The marker covers the one
statement it sits on. An `alter table` block counts as one statement, so a
marker above it covers every op inside. For an index build that is safe for
another reason, such as a table that is small everywhere, use
`# kiln:lock-ok — <reason>`. A malformed marker is itself a failure. So is
a marker that names an unshipped release, or one that excuses nothing.

`--patch-release` is the release-time form. It compares the tree with the
previous patch's tag (`v1.19.0` when `mix.exs` says `1.19.1`) and fails on
any contract-phase step among the migrations added since, marked or not. A
`kiln:lock-ok` marker still excuses a lock. It checks nothing when the
version is a minor, a major or a pre-release, and it fails when the
previous patch's tag is not in the checkout, so fetch tags first. See
[Patch releases and backports](#patch-releases-and-backports).

### Columns the reporting views pin

The SQL reporting views (`kiln_reporting_v1`, [reporting.md](reporting.md))
are a public contract, and Postgres will not alter or drop a column a view
reads. So the views **pin** their columns, and a migration that touches one
fails at deploy even if the old release no longer reads it. The pinned
columns are the ones in `KilnCMS.Reporting.ViewSql.pinned_columns/0` (the core
columns plus `custom_fields`, `archived_at`, `access_password_hash`,
`type_definition_id`) on every content table that has a view, and the
`field_definitions` and `type_definitions` columns in
`KilnCMS.Reporting.ViewSql.pinned_other_columns/0`.

A migration that removes, renames or retypes one of them must, **in the same
`up` or `down` function and before the change**, `DROP VIEW IF EXISTS
kiln_reporting_v1.<table>` **and** `kiln_reporting_v1.<table>_field_values`
(both views of the pair), then re-create the views after it. For a
definition-table column that means every viewed table's pair. A drop in `up`
does nothing for `down`, which runs on its own. The check applies to `up`,
`down` and `change` and the module's functions each one calls (a drop in a
function called before the change counts), to the `alter table` DSL and to
raw `ALTER TABLE ... DROP COLUMN / RENAME COLUMN / ALTER COLUMN ... TYPE` in
an `execute` or a `repo().query!`. The
change is still a contract change, so it also needs the usual
`kiln:contract-ok` marker, but the marker alone does not satisfy this rule;
only dropping the views does. Re-creating the views with changed columns is
a breaking change to the SQL contract: ship it as `kiln_reporting_v2`.

### New values in an atom column

An Ash `:atom` attribute is stored as text, and adding a value to its
`one_of` list needs no migration, so `mix kiln.migrations.check` has nothing
to flag. The older release is still the problem. Plain `:atom` loads stored
text with `String.to_existing_atom/1`, and when the release has no such atom
the read fails, and with it every list, export or bulk update that meets the
row. A new value written by release N therefore breaks release N-1's reads of
that table during a rolling deploy, and again after a rollback, for as long as
the row exists (#2509).

`KilnCMS.Types.KnownAtom` is the fix. Used in place of `:atom` on a table
column, it loads a stored value outside `one_of` (or one that names no atom
at all) as `%KilnCMS.Types.UnknownAtom{value: "the_text"}` instead of failing,
and creates no atom from database text. Writes stay strict: input is cast as
`:atom` casts it and `one_of` still applies. Switching costs no migration,
because the storage stays text.

So the rule for a column, or an embedded attribute, that will grow:

1. **Release N:** change the attribute from `:atom` to `KilnCMS.Types.KnownAtom`
   (keep `one_of`), and give every reader of the column a clause for
   `%UnknownAtom{}`. A `case` on the known values falls through to its
   catch-all, since the struct equals no atom. `mix ash.codegen --check`
   stays clean.
2. **Release N+1 or later:** add the new value. N is now the oldest release
   that can run beside it, and N reads the row.

The switch has to ship **at least one release before** the first new value,
for the same reason a contract step waits a release. `Security.Event.type`,
`Notification.event`, `ApiKey.access`, `FormField.field_type`,
`FormFieldCondition.action` (#2262), `User.notify_on_backup` (#2229, new
as `KnownAtom`; an unknown value reads as `:failures`),
`Security.AlertDispatch.channel` (#3496), `Backups.RunDestination.status`
(#2220), `Backups.Run.origin` (#2225), `Backups.Lock.step` (#2225,
below) and `Backups.OperationHold.operation`, `status` and `components`
(#2228, new as `KnownAtom`; `components` is a `{:array, KnownAtom}`, and an
unknown `status` still holds the backup, below) and
`Security.UpgradeRequest.state` and `Security.UpgradeReport.outcome`,
`reason` and `trigger` (ADR 0121, new as `KnownAtom`; a request in an unknown
state is open in no sense, and an unknown outcome closes no request) are
already `KnownAtom`.
So is every atom column of an AshOban-triggered resource (#3508, below), and
six settings of a custom field, `FieldDefinition.width`, `format`,
`on_target_delete`, `schema_org_property`, `localization` and
`default_source` (#3890, below).

**Readable is not the same as honoured.** `KnownAtom` keeps the older release
reading the row; it can't make it do what the new value means. Say in the
upgrade note what the older node does with it. `FormField.field_type` is the
example: `page_break` (#2266) and `file` (#2263) were each added without a
migration, and a node on an older release skips a field of a type it doesn't
know. For a `file` field that means a page it draws has no file input and a
submission it takes stores no file, even when the field is required. So the
note for such a value reads: add file fields only once every node runs the
new release, and switch off the forms that need a file before rolling back
([Before you upgrade or roll back file fields](forms.md#before-you-upgrade-or-roll-back-file-fields)).

**A setting whose value readers branch on** needs one documented fallback, and
one function that answers it. A reader that tests for the value it leaves out
(`format != :plain`, `not is_nil(default_source)`) takes an `UnknownAtom` for
whatever is left, which may be the unsafe side. The custom field settings are
the example (#3890). Each is read through `KilnCMS.CMS.FieldDefinition`:

| Setting | A value this release doesn't know | Read it through |
| --- | --- | --- |
| `width` | is the full row | `width_of/1` |
| `format` | is sanitized when the field is written, and shown as text, never as HTML | `sanitized_text?/1`, `rich_text?/1` |
| `on_target_delete` | refuses the purge, as `:restrict` does; the nightly purge leaves the record out | `target_delete_of/1` |
| `schema_org_property` | names nobody in the structured data | `schema_org_property_of/1` |
| `localization` | is `:localized`: each translation keeps its own value | `localization_of/1` |
| `default_source` | fills nothing in | `default_source_of/1` |

- **The stored value is kept.** Editing another setting, a field sync import
  that doesn't name the key, and saving the field under **Fields** all leave
  it, with the options that depend on it (a widget, constraints, the Portable
  Text switch, a default). Choosing a value this release knows replaces it.
  Changing the field's type clears the settings that spoke about the old type.
- **The field stays visible**, unlike one of an unknown `field_type`. Fields
  marks it "newer setting" and shows the stored text in the form.
- **APIs answer the stored text.** `format`, `on_target_delete`,
  `schema_org_property` and `default_source` are public, so JSON:API and MCP
  may return a string outside the documented list. The schema export reports
  the fallback instead.
- **Input stays strict.** A write that names the unknown value is refused, by
  API and by field sync alike. An export from the newer release imports into
  this one only where the field already holds that value.
- **A field can't be made private** while its `localization` is unknown, since
  the mode may be one that lets other translations inherit the value.

**A column an AshOban trigger reads** needs its trigger to name the values it
handles, too. `KnownAtom` lets the worker load the row, but a trigger whose
`where` ignores the column still schedules a row it can do nothing with.
`AlertDispatch.channel` is the example: `:platform_notice` was added to
`one_of` (#2811) while the column was still plain `:atom`, so v1.13.0
schedules every pending platform notice and fails all ten attempts on the
load, re-queued for as long as the row is under a day old
([For operators](security-alerts.md#for-operators)). Its triggers now say
`channel in [...]`, and a test fails when `one_of` holds a channel the
delivery trigger leaves out. Name the values a trigger handles rather than
the ones it skips (`in`, not `not in`), so a value a later release adds is
never picked up.

A trigger's worker loads the whole row, so an unknown value in a plain `:atom`
column fails the job even when the `where` never reads that column, and the
scheduler queues it again for as long as the row matches.
`test/kiln_cms/triggered_atom_columns_test.exs` therefore fails on any plain
`:atom` column of a core resource a trigger runs on. Its exception list is
empty, and the test fails if anything is put on it: a new column on one of
those resources is a `KnownAtom` from its first release. It doesn't check an
overlay's own domains.

What this release does with a value it doesn't know, column by column. The
columns that carry access (roles, audiences, a membership's status and a
record's workflow state) follow under "A column that grants access",
below:

| Column | A row with a value this release doesn't know |
| --- | --- |
| `Analytics.ReferrerDay.source` | gets no line, and hides the whole breakdown of that page and day: the other sources would otherwise give its count away by subtraction. A total that includes that day is hidden too. |
| `FormSubmission.status` | is held: not mailed (a queued mail job retries), not counted toward the form's entry limits, not pruned as spam, and not re-marked. **Entries** shows the stored text. Deleting it, the form's own retention and an erasure still work. |
| `FormSubmission.challenge` | is shown as its stored text. |
| `Propagation.kind` | is in none of the propagation numbers and beside no transition on the governance trail. It still settles. |
| `Propagation.cdn_status` | is not settled, since the purge may still be running. It counts as open. |
| `SiteBranding.theme` | is drawn in the standard theme. **Branding** offers the stored value, and saving another setting keeps it. |
| `WebhookDelivery.status` | is not sent (its job retries), pruned, scrubbed or offered for redelivery. **Webhooks** and the governance trail show the stored text. |
| `Federation.Delivery.activity_type` | is delivered as stored. |
| `Federation.Delivery.state` | is not sent (its job retries). |
| `Billing.WebhookEvent.status` and `provider` | is not applied (its job retries), and the sweeper neither re-enqueues it nor gives up on it. A redelivery that finds an unknown status is answered `500`, not acknowledged. An unknown status is never purged; an unknown provider doesn't stop the purge of a settled event. |
| `IdempotentRequest.status` | is neither run again nor replayed: a retry with the key gets a `409` until the hourly prune deletes the row. |
| `ContentRelease.state` | is not scheduled, shipped, rolled back, archived or deleted, and its items can't be edited. They keep holding their records. **Releases** lists it under **Planned** with the stored text. An `/mcp` edit of a record it holds is refused, since it may be about to go live. |
| `expiry_action` of every content type | acts as `:flag`: nothing takes the record down when `unpublish_at` passes, and its health is `:expired`. The content list and the editor show the stored text; the calendar plots it as an expiry. |
| `User.nav_preset` | gets the full sidebar, as `:everything` does. |
| `User.status_marks` | gets status marks in words, as `:words` does. |

- **A held job doesn't wait forever.** It retries on its usual schedule: five
  attempts for form mail (about 81 minutes) and for most webhook deliveries
  (about two minutes), about a day for a retraction, twelve attempts for a
  federation delivery, eight for a payment event (about 15 hours). A content
  release's job is put back for ten minutes, then fails. During a rolling
  deploy, a node that knows the value can take it until then. Once the attempts
  run out, nothing is sent. The row stays as it was, and rolling forward doesn't
  queue the job again, with one exception: the newer release's sweeper picks up
  a payment event that is still `received` or `failed`
  ([The webhook sweeper](memberships.md#the-webhook-sweeper)).
- **A trigger that goes by age alone still runs.** The deletes of referrer
  buckets, propagation records and idempotency keys read none of these
  columns, and the retention they enforce holds for any value. A scheduled
  publish goes by its own date, whatever the `expiry_action`. The end of an
  expired temporary role goes by its date too: an unknown sidebar preference
  must not leave a role in place.
- **A delivery with an unknown status outlives the webhook log's 30 days**,
  payload included, because it may be a failed retraction, or something else
  its release keeps. A release that knows the status decides when it goes.
- **An entry limit can be exceeded** by the entries this release doesn't
  count. A form that was full may take entries again.
- **Content past its date stays public** when its `expiry_action` is unknown.
  After a rollback, look for published records past their `unpublish_at` and
  take down by hand any that must not be read.
- **One of these tables also has a database check.** `billing_webhook_events`
  refuses a status or provider that isn't in its `CHECK` constraints, so a
  release that adds one needs a migration that widens the constraint, too. A
  rollback leaves the wider constraint in place.
- **The API schemas don't change.** `expiry_action` (JSON:API, GraphQL and MCP)
  and a release's `state` (JSON:API) answer the stored text, which is outside
  the documented list. A write that names it is refused; a filter that
  names it matches the stored text. None of the other columns is in the
  JSON:API or GraphQL schema. The CSV export of a form's entries and the
  governance trail's exports give the stored text.

#### A column that grants access

A role, an audience, a membership's status and a content record's workflow
state decide who reads and who writes. For these the rule is one line: **a
value this release doesn't know grants nothing.** Readers name the values
that give access (`role in [:editor, :admin]`, `state == :published`), never
the ones that don't (`role != :viewer`, `state != :draft`), because an
`UnknownAtom` is unequal to every atom and would pass the second kind. The
SQL twin of each check follows the same rule, since Postgres compares the
stored text.

| Column | A row with a value this release doesn't know |
| --- | --- |
| `User.role`, `OrgMembership.role` | is no tier: `KilnCMS.Accounts.RoleGrant.effective_role/1` answers `nil`, and the account has no access to the console or to anything a tier gives, on no roster and under no policy. A live temporary role this release knows still applies. An account with an unknown `User.role` and a membership keeps the membership's tier. |
| `User.granted_role`, `OrgMembership.granted_role` | raises nothing: the standing role holds. The grant still ends on its date, and the expiry trigger clears it. |
| `User.audiences`, `OrgMembership.audiences` | the unknown entry opens nothing; the entries this release knows still do. It stays while nothing rewrites the list. A change to the person's audiences under **Accounts**, or a paid membership starting or ending, writes the list again without it, and the `audiences_changed` event on the security log names what was dropped. |
| `OrgMembership.status` | is not `:active`: the membership gives no tier, no audiences and no seat on a roster. Nobody can approve it here, and neither **Team** nor **Registrations** lists it. **Accounts** shows it as "No access" with the stored text. While the console shares an origin, a platform admin can't remove it, as with a pending one. |
| `Invitation.role` | can't be accepted or re-sent: its link answers that the invitation is no longer valid. **Team** and **Registrations** show the stored text and that this release doesn't know it. Revoking it works, and so does its expiry. |
| `state` of every content type | is not public. Delivery, the published reads of both APIs, search, feeds, the sitemap and webhooks all go by `state == :published`. Staff still read the record in the console and through the APIs. No scheduled job, transition, release or bulk action moves it. An edit is refused with a message that says why, and so are trashing it, restoring it from the trash and deleting it for good; only the system's own bookkeeping (search text, embeddings, computed fields) and the trash's deletion by age still write it. A release that holds it fails instead of shipping. Content exports leave it out, and say how many of each type they left out. |
| `ReleaseItem.prior_state` | says neither that the record was live nor that it was down, so rolling its content release back is refused as a whole and nothing moves. An item whose content is gone is still recorded as undone. |
| `audience` of every content type | is gated, and no reader holds it: not a visitor, not a member, and not an account whose own audiences hold the same stored text. It has no paywall teaser: its address answers 404 to a visitor. Staff read it. The editor offers the stored value, and saving anything else keeps it. Blocks that expand a record into another page treat it as public-only content would be on a gated host: nothing gated is expanded. |
| `MediaItem.audience` | is gated, and no reader holds it. The file stays in private storage, and its download and stream answer 404 to everyone but staff. The media library shows the stored text. |
| `Billing.MembershipTier.audience` | grants nothing, isn't on the join page and can't be bought. **Billing** lists it with a warning. A membership of it can still start and end, and other tiers grant as before. |
| `Newsletter.Segment.audience` | receives public content only. It matches no document, not even one that holds the same stored text. |
| `Billing.MembershipEvent.audiences_added`, `audiences_removed` | decide nothing: the entitlement trail (`KilnCMS.Governance.entitlement_index/2`) returns the stored text. |

- **An account can be locked out by a rollback.** If the newer release gave
  someone a role this one doesn't know, they have no access until a platform
  admin chooses a role for them under **Accounts** or **Team**, or you roll
  forward. The select offers the stored value, so the form never shows a role
  the account doesn't have. **Team** saves the rest of the form and keeps
  it; **Accounts** refuses a save until a role is chosen. Choosing a role this release knows is recorded
  as a grant on the security log, with the stored text as the previous role.
- **A site can be left without an admin.** The last-admin checks count only
  tiers this release knows. If every admin of a site holds an unknown role,
  nobody administers it until a platform admin grants one. A platform admin
  whose own `User.role` is unknown can't. If that is every platform admin,
  the first-run setup page stays closed (an unknown role counts as an admin
  there), and the way back is to roll forward or to set a role from
  `bin/kiln_cms remote`.
- **A password for an account with an unknown role** meets the admin rules,
  the strictest, since the role may be a privileged one where it was written.
- **A pre-1.0 account with an unknown `User.role` is not given its
  default-site membership.** An invitation to another site, a paid
  membership and a site's single sign-on each create that row first, and
  each is refused until someone chooses a role for the account. A payment
  event that needs it retries on its usual schedule. An unknown entry in
  `User.audiences` is left on the account and not copied to the membership.
- **An invitation to a site where the person's membership has an unknown
  status** is refused, and stays open.
- **Removing a person's last membership** lowers an unknown `User.role` to
  `:viewer` and ends an unknown temporary role, as it does for an editor
  (`KilnCMS.Accounts.Changes.RevokeLegacyTier`). The newer release finds the
  account a viewer.
- **Erasure is not blocked by an unknown tier on a membership**, and takes it
  away with the rest. The automatic erasure of an unconfirmed registration
  leaves an account with an unknown `User.role` alone: it erases only plain
  viewers.
- **An audience taken out of `config :kiln_cms, :audiences` reads the same
  way.** Records, files, tiers, segments and people that still hold it load, the
  audience opens nothing, and the record or file is read by staff only. Before this, such a row
  failed to load at all. Choose another audience for the record, or put the
  audience back.
- **Copies fail closed.** Duplicating a record whose audience is unknown,
  making a translation of it, importing it and restoring one of its versions
  are all refused, because each writes the audience as input, and input stays
  strict. Choose an audience this release knows first.
- **The API schemas don't change.** `state` and `audience` (JSON:API, GraphQL
  and MCP) answer the stored text to a caller that may read the record, which
  is outside the documented list; a client that validates responses against
  the OpenAPI enum will reject it. Accounts and memberships are in neither
  API. A write that names an unknown value is refused, and a filter that
  names it matches the stored text.
- **`ReleaseItem.prior_state` is converted too** (#4083), though it isn't on a
  triggered resource, so the test above doesn't cover it. A release item records
  the state its record had, so a new workflow state lands in this column as well
  as in `state`. JSON:API answers the stored text, as above.

**A column that decides what may be deleted** needs every reader to treat an
`UnknownAtom` as "not mine, leave it". `Backups.Run.origin` is the example
(#2225): it became a `KnownAtom` a release before Rescan added `:found` (#3838)
for a set it finds on a destination, which is restore-only and never pruned
(ADR 0064). A run with any origin but `:app` and `:imported`, known or not, is a
foreign set (`KilnCMS.Backups.Run.foreign?/1`):

- **Kept.** Local retention keeps its files outright, before the in-flight
  and newest-backup rules (`KilnCMS.Backups.Retention` reason `:foreign`), and
  names each unit that still has a data file in a `kiln-<stamp>.hold`, so
  cron's `backup.sh prune` keeps it too, after a rollback and during a
  rolling deploy alike. It holds no newest-verified or newest-complete slot
  and counts toward no schedule's keep count. Destination retention never
  deletes it, since it deletes only `origin: :app` runs' units.
- **Ignored by status and freshness.** Backup status, the last good backup,
  the last attempt and each destination's freshness count only
  `origin in [:app, :imported]`, so a newer foreign set never makes a stale
  backup look fresh.
- **Never acted on.** It is never reported, resumed, canceled, re-sent or
  downloaded: each of those names the origins it acts on.
- **Partials left alone.** The partial sweep at the start of an in-app
  backup leaves that stamp's `.partial` files where they are.

History, `bin/backup list` and the run log show its stored text.

`Backups.OperationHold.status` is the other example (#2228): it decides which
backups retention must keep, and it has been a `KnownAtom` since its table
was added.

- **Kept.** The reads name the statuses that don't hold (`not in`, never the
  ones that do), so a status this release doesn't know keeps its backup in
  every backup directory and on every destination, and in a `.hold`. The
  Backups page shows "held (status from a newer release)". This is the
  opposite of an AshOban trigger, which names what it handles.
- **Never acted on.** What that status says about the operation isn't known
  here, so nothing moves the hold. It isn't swept, its `.keep` isn't removed,
  and a platform admin can't release it. The hold lasts until a release that
  knows the status ends it.
- **An unknown `operation` or `components` value doesn't stop the hold.** It
  is kept, swept and released like any other. An unknown operation shows its
  stored text. An unknown component never counts as verified or present, so
  a `waiting` hold with one never becomes `ready`, and a `ready` one can't
  be pinned.
- **New values** follow the two-release rule above: add one no earlier than
  the release after the one that adds this table.


**A column a queued job also names** needs every path that meets an
unknown value to leave it to the release it belongs to. `Backups.Lock.step`
became a `KnownAtom` one release before the first new backup step (#2225),
so the lock row still loads when it names a step this release doesn't have:
after a rollback from the release that adds one, or on an older node during
that release's rolling deploy. The step job in Oban names the same step.

- **The step job waits, then cancels itself.** Before it does anything else
  (registers, checks which node should run it, or claims the lock),
  `KilnCMS.Backups.StepWorker` checks the job's `step` against
  `KilnCMS.Backups.Lock.steps/0`. An unknown one snoozes 30 s at a time,
  without spending an attempt, up to 20 times: about 10 minutes per attempt,
  so a node that knows the step can pick it up meanwhile. Then the attempt
  fails (`:unknown_step`) and the job retries after its backoff. Only the
  last of its four attempts cancels it, and logs "names a step this release
  doesn't know".
- **The next heartbeat's reap frees the lock.** `Chain.reap/0` runs on every
  beat (30 s) and releases a lock whose step job was canceled, so the
  waiting request is promoted. With no node left that knows the step (a full
  rollback), the four attempts and the 1, 5 and 15 minute backoffs between
  them hold the lock for about an hour, and backups pause that long.
- **No Run is failed and no failure manifest is written.** What the run and
  its work directory should say is the newer release's call, and a failure
  manifest written by this one could replace a good set's. The run reads
  `Running` until the stale-run check fails it, 2 h 15 min after its last
  update.
- **A reclaim requeues the job without writing the step back.** When the
  node running the step stops, `Chain.reclaim_stale/0` moves the lock to a
  replacement job that carries the old job's args, and leaves the stored
  step text as it is (`KnownAtom` refuses an `UnknownAtom` as input). With
  no attempts left it releases the lock as the reap does.
- **The Backups strip shows "Working", with no progress bar**
  (`Progress.percent/3` is `nil` for an unknown step).

See
[Rolling back past a new backup step](#rolling-back-past-a-new-backup-step).

**A column that grants authority** needs one more thing: at authentication,
an `UnknownAtom` must grant nothing. A value the older release doesn't know
may be narrower than anything it knows, so it can't fall through to a
default. `ApiKey.access` is the example (#2604):

- **The sign-in filter is the only gate.** `User.valid_api_keys` admits a key
  only when its scope is in `KilnCMS.Accounts.ApiKey.Scope.known/0`, so an
  unknown-scope key is refused exactly as a revoked one. The content policies
  are not a second gate: their write check admits only `:read_write`, but the
  drafts-only clamps match `:draft_write` exactly, so an actor carrying an
  unknown scope would read as its owner if the filter let it through.
  Hardening the clamps is tracked in
  [#3316](https://github.com/The-Verscienta/kiln_cms/issues/3316).
- **Mint keys with a new scope only once every node runs the release that
  introduced it.** Until then an older node refuses them, so a service using
  one fails on some requests and not others.
- **The guarantee holds back to the release that made `access` a
  `KnownAtom`, and no further.** A release older than that loads a stored
  scope whose name is an existing atom (`"admin"`, say) as that atom and
  signs the key in, since its filter doesn't look at the scope. So the first
  new scope ships no earlier than the release after that one.

The same hazard, and the same two-step rule, covers:

- **`{:array, :atom}` columns.** `{:array, KilnCMS.Types.KnownAtom}` loads an
  unknown item as `UnknownAtom` and the rest as atoms.
- **An `:atom` attribute inside an embedded resource** (a block, a group
  field: one JSON tree per record, D3). With plain `:atom`, an unknown value
  fails the cast of the whole tree, so the record does not load at all.
  `KnownAtom` (and `{:array, KnownAtom}`) loads it as `UnknownAtom` there
  too, and dumps it back to its stored text unchanged. Switch the
  embedded attribute a release before adding a value, as for a column.
- **An `:atom` column without `one_of`.** It fails the same way on a value the
  older release has no atom for. `FieldDefinition.field_type` was one: the
  `key_value`, `telephone` and `address` types added since v1.8.0 break v1.8.0's
  field-definition reads
  ([#2605](https://github.com/The-Verscienta/kiln_cms/issues/2605)).

An **open set**, whose values follow a registry rather than a list in the
attribute (field types, which plugins add to), cannot take `one_of`. Make it
a `KilnCMS.Types.KnownAtom` without `one_of`, and check membership in the
registry yourself:

- **On write,** a validation refuses a value the registry doesn't list
  (`Validations.KnownFieldType`).
- **On read,** decide what a row of an unregistered value means. For
  `FieldDefinition`, a resource-level preparation
  (`Preparations.RegisteredFieldTypes`) filters such rows out in SQL, so
  nothing downstream meets one. The few readers that must see them (the
  value-keeping write, private-field masking, the Fields screen's delete)
  pass `FieldDefinition.all_types_context/0` and handle
  `FieldDefinition.unknown_type?/1` themselves.

With that in place, a value can join the registry in any release, and a
rollback, or removing the plugin that supplied it, only hides the rows.

`test/kiln_cms/atom_columns_test.exs` holds the line: it walks the core
domains (as `config/config.exs` lists them) and the core's embedded resources,
and fails on any `:atom` or `{:array, :atom}` attribute without `one_of` that
is not on its reviewed list. Use `KnownAtom`, add `one_of`, or add the
attribute to the list with the reason an unknown value can't reach it. A
downstream project's own domains are not checked.

One widening needs the same two-release treatment although it adds no
atom:

- **`FieldDefinition.link_field_types/0`.** Link fields may only have these
  types. A link field of a type the older release filters out is missing from
  its parent's definition there, so a save of the parent's value from the
  editor drops that key from each connection.

  A group's or an item type's sub-fields (`row_field_types/0`) needed the same
  up to v1.19. A later release **holds** the value of a sub-field of a type it
  does not know (`KilnCMS.CMS.HeldSubFields`): it stays in its row, and a write
  that would lose it is refused. Rolling back to v1.19 or earlier is still
  unsafe for a `:business_hours` sub-field, which those releases drop from each
  row they save.

**The types that may be `multiple`** (`KilnCMS.CMS.ScalarLists.types/0`,
`Changes.ClearMultiple.list_types/0`, which since v1.12.0
include every `Kiln.FieldType` whose `multiple?/0` answers `true`) needed the
same until that release. From it on, a release that meets a `multiple` field
of a type it can't list **holds** it (`FieldDefinition.held_list?/1`, #2680):
the stored lists are kept and served, a write that changes one is refused,
the editor shows it read-only, and filtering or sorting on it is a `400`.
Only an admin's save in the fields admin narrows it; a reorder, a field sync
or another field's rename leaves it a list. So a type can become
list-capable in one release, and a rollback to a release that holds lists
needs no preparation for it. A plugin's `multiple?/0` follows the plugin's
version, not Kiln's, which is why this one release ships both the callback
and the holding. Rolling back to a release before it does need preparation:
see [Rolling back past plugin list fields](#rolling-back-past-plugin-list-fields).

#### Rolling back to v1.8.0

v1.8.0 predates `KnownAtom`, so rows the current code wrote with a value
v1.8.0 does not know break its reads. Before rolling back to v1.8.0, run this
once against the database:

```sql
DELETE FROM notifications
WHERE event IN ('registration_pending', 'security_alert', 'security_notice');
DELETE FROM api_keys WHERE access = 'draft_write';
```

- **Notifications.** A registration notice or a security alert breaks the
  bell, the inbox and "mark all read" for its recipients on v1.8.0. The
  registration notices are reminders about the registration queue, which
  itself is untouched.
- **API keys.** Draft-write keys stop working on v1.8.0 whatever you do,
  because it has no `draft_write` scope. Left in place, the key's own lookup
  and the site's list on the API keys page fail; deleted, the page loads.
  Mint the keys again after rolling forward. Never `UPDATE` them to
  `'read'` instead: that silently changes what a key someone already holds
  can do.
- **Security events** need nothing: v1.8.0 has no security log, so it never
  reads `security_events`.

**Custom fields** of a type added since v1.8.0 need a decision per field,
because deleting a field deletes the values every record holds in it:

1. **Find the `key_value`, `telephone` and `address` fields.** v1.8.0 has no
   atom for any of them, so while one exists every field-definition read fails there: the
   Fields screen, the content editor, every save of a record with custom
   fields, and delivery.

   ```sql
   SELECT org_id, content_type, type_definition_id, name, field_type
   FROM field_definitions WHERE field_type IN ('key_value', 'telephone', 'address');
   ```

2. **Back up.** A database backup keeps the values. A field export
   (`GET /editor/fields/export.json` or `KilnCMS.CMS.FieldSync.export/1`)
   keeps only the definitions.
3. **Delete them on the current release,** from a remote console
   (`bin/kiln_cms remote`), so their values are removed from every record
   and the caches are cleared:

   ```elixir
   for org <- KilnCMS.Accounts.list_organizations!(authorize?: false),
       field <-
         KilnCMS.CMS.list_field_definitions!(
           authorize?: false,
           tenant: org.id,
           query: [filter: [field_type: [in: [:key_value, :telephone, :address]]]]
         ) do
     KilnCMS.CMS.destroy_field_definition!(field, authorize?: false, tenant: org.id)
   end
   ```

   A field that another field's condition reads is refused ("is used in the
   conditions of …; remove those conditions first"): remove the condition
   and run the loop again. A plain
   `DELETE FROM field_definitions WHERE field_type IN ('key_value', 'telephone', 'address');`
   also unblocks v1.8.0, but leaves the values in each record's
   `custom_fields` until v1.8.0 next saves it, and running nodes keep the
   rows cached until they restart.
4. **Decide on the other new types.** v1.8.0 loads `email`, `color`, `slug`,
   `time`, `json`, `range` and `link` fields, but refuses to save a record
   with a value in one ("has an unregistered field type"), and a map value
   (`range`, `link`, a `json` object) can stop its editor opening the
   record. The same goes for a `multiple` field of type `integer`, `float`,
   `date`, `datetime` or `url` (scalar lists, #2289), and for a list field
   of a plugin type ([Rolling back past plugin list fields](#rolling-back-past-plugin-list-fields)
   has the query). Delete those fields as
   in step 3, or leave the records that use them alone until you roll
   forward. To find them:

   ```sql
   SELECT org_id, content_type, type_definition_id, name, field_type, multiple
   FROM field_definitions
   WHERE field_type IN ('email', 'color', 'slug', 'time', 'json', 'range', 'link')
      OR (multiple AND field_type IN ('integer', 'float', 'date', 'datetime', 'url'));
   ```

The steps were run against the current release; what v1.8.0 does with what
is left is read from its code, not tried on a v1.8.0 deployment.

A rollback to a release that already has `KnownAtom` on a column needs none
of this for that column: the older release shows the row as unrecognized.
For field definitions that is every release from the one that fixed #2605:
it hides a field of a type it doesn't know and keeps the field's values
(see [Delete a field of an unknown type](extending-content.md#delete-a-field-of-an-unknown-type)).

### Rolling back past plugin list fields

From v1.12.0 (#2680), a plugin field type can hold a list
(`c:Kiln.FieldType.multiple?/0`, `kiln_plugin` 1.6). v1.11 and earlier don't
know that a plugin type can be a list, and they hold a field only when its
type is unknown, so a list field of a plugin type is an ordinary
single-value field there that happens to store arrays. What that means,
read from v1.11's code rather than tried on a v1.11 deployment:

- **Delivery** serves the stored arrays unchanged, but the **schema export**
  describes a single value, so a typed client generated from it is wrong
  for those fields.
- **The content editor** renders the type's single input with the whole
  list in it: text items run together, numbers come out as characters, and
  a number above 255 can stop the record opening. Saving the record sends
  what that input shows through the type's `cast/2`, which either refuses
  the save or replaces the list with one value.
- **Writes** that leave the field out keep the list. A write that sends an
  array hands the whole array to `cast/2`, which most types refuse.
- **Restore, publishing a working copy and duplicate** carry a record's
  values through `cast/2` too, so they fail for a record holding a plugin
  list when the type refuses a list.
- **Filtering** the field by a value matches no record: the operand is
  compared with the whole stored array.
- **The fields admin** offers no list choice for a plugin type, and saving
  the field there, or reordering the fields around it, clears its `multiple`
  flag while every record keeps its array. After rolling forward again, edit
  the field and choose **A list** to make it a list once more; the stored
  arrays are kept as they are.

Before rolling back, find those fields:

```sql
SELECT org_id, content_type, type_definition_id, name, field_type
FROM field_definitions
WHERE multiple AND link_of_id IS NULL AND group_of_id IS NULL AND flex_of_id IS NULL
  AND field_type NOT IN ('media', 'reference', 'group', 'flexible', 'string', 'select',
                         'integer', 'float', 'date', 'datetime', 'url', 'email',
                         'telephone', 'color', 'slug', 'time');
```

Then, for each, either leave its records, and the fields admin, alone until
you roll forward, or remove the lists on the current release first: edit the
field in **Fields**, choose **One value** and save, which keeps each record's
first item, or delete the field, which deletes its values. Back up the
database before either.

**Rolling deploys.** Don't make a plugin field a list until every node runs
v1.12.0 or later: a node still on v1.11 treats it as above.

### Rolling back past backup destinations

Backup destinations (#2220, v1.11.0) record a stored
destination's results under a `dest:<uuid>` key in each backup run's
artifacts. v1.10 and earlier validate those keys on every write to a run
and know only `local` and `rclone:`, so they refuse to write a run that
carries one: its finish, its fail, and retention's mark-pruned. Nothing
breaks a read. What it means in practice:

- **Don't run a backup while a multi-node deployment is part-way through
  the upgrade.** The off-site step became one job per destination, and a
  v1.10 node that picks one up copies only to `BACKUP_RCLONE_REMOTE`; the
  new release then records the other destinations as "not attempted", and
  a v1.10 node that writes the run is refused. Pause the in-app schedules
  and the cron entry for the length of the deploy if one could fire.
- **After rolling back to v1.10**, backups go to `BACKUP_DIR` and
  `BACKUP_RCLONE_REMOTE` only: v1.10 ignores the `backup_destinations`
  table and the new `backup_runs` columns. A run sent to a stored
  destination before the rollback reads wrong in History there: its files
  are never marked pruned when local retention deletes them, its chip
  names the destination by its raw key, and once its local files are gone
  it reads "missing" rather than "off-site only". Rolling forward again
  shows it correctly. There is nothing to run before the rollback.

The release that adds destinations accepts `dest:<uuid>` keys, and stores
a run's `offsite_status` and each destination's status as
`KilnCMS.Types.KnownAtom`, so a later release can add values to those two
without breaking it. A new kind of artifact destination key, or a new
status inside an artifact's `destinations` map, would still be refused by
it the same way.

### Rolling back past SFTP destinations and prune ownership

v1.12.0 adds two backup changes whose migrations only add columns, so a
rollback to v1.11 needs nothing run first. What changes once you are back,
read from v1.11's code rather than tried on a v1.11 deployment:

- **SFTP destinations** (#2222, the `add_backup_destination_host_key`
  migration). v1.11 has no adapter for the `sftp` kind, so it treats an SFTP
  destination as one whose plugin was removed: the row stays listed, and
  each backup records it failed until a platform admin disables or deletes
  it. The `host_key` column and `BACKUP_SFTP_PRIVATE_HOSTS` are ignored.
  Rolling forward again brings the destination back with its trusted key.
- **Prune ownership** (GHSA-rx2c-h7cx-wmfj, the `destination_prune_ownership`
  migration). v1.11 ignores `backup_destinations.adoptions` and
  `backup_uploads.dir_id` and prunes a destination as before: everything
  any backup run recorded sending there, including runs a database restored
  from another server carries. On a server whose database came from another
  server's backup, untick "Delete its old backups (retention)" on the
  shared destinations for as long as it runs v1.11.

### Rolling back past WebDAV destinations

The release that adds the **WebDAV server** destination (part of #2222)
has no migration: a WebDAV destination is a row of the existing
`backup_destinations` table, with its URL and username in `settings` and
its password in `secrets_encrypted`. A rollback needs nothing run first.
Once you are back on a release without it:

- that release has no adapter for the `webdav` kind, so it treats a WebDAV
  destination as one whose plugin was removed: the row stays listed, and
  each backup records it failed until a platform admin disables or deletes
  it. If a plugin of yours registers a `webdav` kind, the rows go to that
  plugin's adapter instead, with settings it may not understand;
- `BACKUP_WEBDAV_PRIVATE_HOSTS` is ignored.

Rolling forward again brings the destination back as it was.

### Rolling back past backup directory queues

From v1.11.0 (#2845), a backup step that must run where
its backup directory is waits in that directory's own Oban queue,
`backup_dir_<id>`, which only the current release starts. A step waiting
there when you roll back never runs, and the older release neither takes it
back nor fails it, so the backup holds the lock until a platform admin
cancels it. Before rolling back, cancel the running backup or let it finish,
and check that no job waits in a `backup_dir_` queue; the query and the
rest are in
[Rolling back past backup directory queues](backups.md#rolling-back-past-backup-directory-queues).
The two nullable `backup_node_beats` columns the release adds stay; the
older release ignores them.

### Rolling back past form mail jobs that carry ids

From v1.11.0 (#2992), the form notification and
autoresponder jobs carry `form_id`, `org_id` and `submission_id`, and the
worker reads the submission when it runs. A release before it knows only
the old shape, which carried the submitted `data`. No migration is
involved; the job args are the contract.

- **During a rolling deploy**, an old node that picks up a new-shape job
  fails it, and Oban retries it on the mail backoff (five attempts over about
  81 minutes). Once a new node takes it, the mail goes out: delayed, not
  lost. From v1.11.0 through v1.15.1, a job queued by an old node is still
  delivered by a new one.
- **From the release that includes #3445** (after v1.15.1), the workers no
  longer read the old shape. A job that a release before v1.11.0 queued is
  **cancelled unsent** when a node of that release picks it up: the mail is
  never sent, and the job is listed as a delivery failure on `/editor/mail`
  (platform admins) with the reason "queued by a release before 1.11". From
  the release that includes #3888 (after v1.18.1) it is also listed on the
  site's `/editor/site-mail`; one cancelled by v1.16.0 to v1.18.1 is not.
  Its `data` and `to` are dropped from the row, so rolling back
  afterwards cannot resend it either. To avoid it,
  upgrading from a release before v1.11.0:
  - **Step through** any release from v1.11.0 to v1.15.1 first, and let the
    `mail` queue drain on it. This is the way that works with a rolling
    deploy.
  - Or **stop all traffic**, so nothing takes new submissions, leave an old
    node running until the `mail` queue is drained, stop it, and only then
    start the new release. Draining while old nodes still serve does not
    help: they keep queuing the old shape, and the new nodes cancel it.

  The queue is drained when this returns 0:

  ```sql
  SELECT count(*) FROM oban_jobs
  WHERE worker IN ('KilnCMS.Forms.NotificationWorker', 'KilnCMS.Forms.AutoresponderWorker')
    AND args ? 'data'
    AND state IN ('available', 'scheduled', 'retryable', 'executing');
  ```

  To find what was not sent after the upgrade (the form's id stays in the
  row; the submissions are on the form's Entries tab):

  ```sql
  SELECT id, worker, args->>'form_id' AS form_id, cancelled_at FROM oban_jobs
  WHERE worker IN ('KilnCMS.Forms.NotificationWorker', 'KilnCMS.Forms.AutoresponderWorker')
    AND ((state = 'cancelled' AND errors::text LIKE '%queued by a release before 1.11%')
      OR args @> '{"unsent": true}');
  ```
- **After rolling back**, every new-shape job still queued fails all five
  attempts and is discarded. The staff notifications and confirmations for
  those submissions are never sent; the submissions themselves are stored
  and on the Entries tab. To avoid it, let the `mail` queue drain before you
  roll back (no `NotificationWorker` or `AutoresponderWorker` job in
  `available`, `scheduled` or `retryable`).
- **A confirmation is not sent for a submission that a node before v1.16.0
  takes** while newer nodes already run a release after v1.18.1. Such a node
  doesn't store which address the sending limits were counted for, and the
  newer release mails no other. The submission is on the Entries tab, and the
  log says so at info level. To avoid it, step through any release from v1.16.0
  to v1.18.1.
- The boot-time run of `KilnCMS.Jobs.PrivateArgsScrub` can land on an old
  node during the deploy, which has no such worker, so the attempt fails and
  the job can end up discarded. That is harmless: the daily run, and the
  next boot, do the same work.

The automation jobs change shape one release later (v1.12, #2992): they
write the event payload sealed (`"sealed"`) instead of in the clear
(`"payload"`). v1.11 already reads both, so a v1.12 node and a v1.11 node
can run side by side, and rolling back to v1.11 runs the sealed jobs
still queued. A release before v1.11 reads only `"payload"`, so before
rolling back that far, let the `default` queue drain of
`KilnCMS.Automation.DispatchWorker` and `KilnCMS.Automation.RuleWorker`
jobs. From v1.12.0 through v1.15.1 a node still runs a clear-payload job a
v1.11 node queued. From the release that includes #3445 it no longer
does: such a job is cancelled without running its rule (reason "event
payload not available"), and the payload is dropped from its row. No page
lists these cancels; they are only in `oban_jobs`. Upgrading from v1.11.x or
earlier, step through a release from v1.12.0 to v1.15.1 first, or stop every
old node and let the `default` queue drain of those two workers (no such
job whose args hold `payload` in `available`, `scheduled`, `retryable` or
`executing`) before starting the new release. Draining while old nodes
still serve does not help, for the reason above.

To drop the private args that finished jobs still hold, for instance after
restoring a backup taken before the upgrade, run
`bin/kiln_cms eval 'KilnCMS.Release.scrub_job_args()'`
([Job args retention](data-flows.md#job-args-retention)).

### Rolling back past workflow and task mail jobs that carry ids

From v1.11.0 (#3019), workflow mail
(`KilnCMS.Notifications.WorkflowMailWorker`: review requests, published and
returned-to-draft mail, comment and mention mail) and task mail
(`KilnCMS.Notifications.TaskMailWorker`: a task assigned, the daily digest)
carry ids, and the worker reads the recipient, the address and the rest when
it runs. A release before it knows only the old shape, which carried the
address (`to`), the title and the actor's name. No migration is involved;
the job args are the contract.

- **During a rolling deploy**, an old node that picks up a new-shape job
  fails it (the new args have no `to`, `title` or task `kind`, on purpose,
  so the old code cannot send it anywhere), and Oban retries it on the mail
  backoff: eight attempts, the last about 15 hours 21 minutes after the
  first. Once a new node takes it, the mail goes out: delayed, not lost.
  From v1.11.0 through v1.18.1, a job queued by an old node is still
  delivered by a new one, but only to an account that existed when the job
  was queued and still holds its address, and only if it passes the rules
  its args can be checked against and the suppression lists.
- **From the release that includes #3888** (after v1.18.1), the workers no
  longer read the old shape. A job that a release before v1.11.0 queued is
  **cancelled** when a node of that release picks it up: this release does
  not send the mail, and the job is listed as a delivery failure, badged
  "not sent", on `/editor/mail` and the site's `/editor/site-mail`, with the
  reason "queued by a release before 1.11". Its address, title, actor name
  and excerpt or note are dropped from the row, so rolling back afterwards
  cannot resend it either. The in-app notifications were written when the
  events happened, and tasks are on `/editor/tasks`. To avoid it, upgrading
  from a release before v1.11.0:
  - **Step through** a release from v1.12.0 to v1.15.1 first, and let the
    `mail` and `default` queues drain on it. This is the way that works with
    a rolling deploy. Any release from v1.11.0 to v1.18.1 delivers these
    workflow and task mails, but v1.16.0 and later already cancel old form
    mail and automation jobs (see
    [form mail jobs](#rolling-back-past-form-mail-jobs-that-carry-ids)), so
    only v1.12.0 to v1.15.1 is safe for all of them. From a release before
    v1.10.0, also drain the `mail` queue before the step (the last item in
    this list says why).
  - Or **stop all traffic** (visitors and editors), leave an old node running
    until the `mail` queue is drained, stop it, and only then start the new
    release. Draining while old nodes still serve does not help: they keep
    queuing the old shape, and the new nodes cancel it.

  The queue is drained of them when this returns 0:

  ```sql
  SELECT count(*) FROM oban_jobs
  WHERE worker IN ('KilnCMS.Notifications.WorkflowMailWorker', 'KilnCMS.Notifications.TaskMailWorker')
    AND args ? 'to'
    AND state IN ('available', 'scheduled', 'retryable', 'executing');
  ```

  To find what was not sent after the upgrade:

  ```sql
  SELECT id, worker, coalesce(args->>'event', args->>'kind') AS mail,
         args->>'org_id' AS org_id, coalesce(cancelled_at, discarded_at) AS ended_at
  FROM oban_jobs
  WHERE worker IN ('KilnCMS.Notifications.WorkflowMailWorker', 'KilnCMS.Notifications.TaskMailWorker')
    AND args @> '{"unsent": true}';
  ```

  Two rare cases, both when a node is lost mid-job. If an old node was lost
  after it sent an old-shape mail but before the job was recorded as done,
  the new release lists that mail as not sent, although it went out. And if
  a new node is lost while cancelling one and a node from v1.11.0 to v1.18.1
  takes the job next (a rolling deploy, or after rolling back), that node
  completes it without sending and without listing it. A node before v1.11.0
  fails it instead, and Oban retries it.
- **A task digest can go out twice** across the deploy. The digest job is
  unique for 20 hours by its args, and an old-shape and a new-shape digest
  for the same person have different args. It takes a digest run that failed
  part-way on one release and was retried on the other.
- **After rolling back**, every new-shape job still queued fails all eight
  attempts and is discarded. Those mails are never sent. The in-app
  notifications were written when the event happened; a digest has none. Each failure reaches
  Sentry, with ids only, and the discarded jobs are listed as delivery
  failures on `/editor/mail` (and the site's `/editor/site-mail`) under the
  domain "unknown". To avoid it, let the `mail` queue drain before you roll
  back (no `WorkflowMailWorker` or `TaskMailWorker` job in `available`,
  `scheduled` or `retryable`).
- **Upgrading from a release before v1.10.0** to one from v1.11.0 to
  v1.18.1: v1.10.0's
  migration `20261113071933_require_second_factor` gave every existing
  account the migration's time as its creation time (`users.inserted_at`).
  An old-shape job still waiting when you upgrade straight from 1.9.x was
  queued before that time, so it finds its recipient "created after the
  job" and sends nothing. The mail is lost, not misdelivered. Drain the
  `mail` queue before such an upgrade if those mails matter.

Old-shape jobs drop their address, title, actor name and excerpt or note
from their row when they finish (or are cancelled), and `KilnCMS.Jobs.PrivateArgsScrub` drops
them from rows that finished under the previous release.

### Rolling back past backup reports

From the release after v1.13.0 (#2229), the write that gives a backup run
its outcome also queues its report, `KilnCMS.Backups.ReportWorker`, in the
same transaction, and that job queues one `KilnCMS.Backups.ReportMailWorker`
job per platform admin to email
([Reports and alerts](backups.md#reports-and-alerts-2229)). Both run on
the `mail` queue and carry ids only: `run_id`, `finished_at`, and for the
mail job `user_id`. One expand-only migration adds `users.notify_on_backup`
(text, not null, default `failures`) and `backup_runs.last_failed_at`
(nullable).

- **During a rolling deploy**, a report job that an old node picks up
  fails there (it has no such worker) and retries. Both workers take 20
  attempts; on a new node they wait out the mail backoff
  (`KilnCMS.Mail.backoff_seconds/1`, about five days in all), and on an old
  one Oban's default backoff. Once a new node takes the job, the report goes
  out: delayed, not lost.
- **A run an old node finishes during the deploy gets no report**, and no
  "recovered" email if it was a resume of a failure: the old code has no
  hook on the write. The run is in History as usual.
- **Before rolling back**, let the `mail` queue drain of
  `KilnCMS.Backups.ReportWorker` and `KilnCMS.Backups.ReportMailWorker`
  jobs (none in `available`, `scheduled` or `retryable`; a failed run's
  report is scheduled a minute out). The older release fails every one
  still queued until its 20th attempt discards it, and those reports are
  never sent.
- **After rolling back**, the older release shows a "A backup failed" or
  "A backup reached only some destinations" bell row as a generic
  notification that links to the inbox, and does not count them in another
  site's console. It ignores `users.notify_on_backup` and
  `backup_runs.last_failed_at`, which stay and apply again after the next
  upgrade. Rolling the pin back is otherwise safe: the older release never
  writes either column, and the default fills `notify_on_backup` for
  accounts it creates.

### Rolling back past backup schedule pings

From the release after v1.13.0 (part B of #2229), a backup schedule can
have a ping URL, and the write that gives a scheduled run its outcome also
queues one `KilnCMS.Backups.PingWorker` job per schedule, in the same
transaction
([Ping an outside check after each scheduled backup](backups.md#ping-an-outside-check-after-each-scheduled-backup)).
The jobs run on the `webhooks` queue and carry ids, the ping's kind and the
run's `finished_at`, never the URL. The `add_backup_schedule_ping`
migration adds five nullable columns to `backup_schedules`: `ping_url`,
`last_ping_at`, `last_ping_kind`, `last_ping_error` and
`last_ping_run_finished_at`.

- **During a rolling deploy**, a ping job an old node picks up fails there
  (it has no such worker) and retries. The worker has five attempts, so a
  newer node usually takes it: the ping is late, not lost. A scheduled run
  an old node finishes queues no ping, and the check alerts if the next
  one is late.
- **Before rolling back**, let the `webhooks` queue drain of
  `KilnCMS.Backups.PingWorker` jobs (none in `available`, `scheduled` or
  `retryable`). The older release fails every one still queued until its
  fifth attempt discards it, and those pings are never sent, so their
  checks alert.
- **After rolling back**, the older release ignores the five columns and
  sends no pings at all, so every check with a schedule's URL alerts once
  its period passes. Pause or delete those checks at the service, or point
  `BACKUP_PING_URL` at one for cron. The URLs stay in the database and
  apply again after the next upgrade.
- **The older release's staging scrub doesn't clear `ping_url`.** A
  staging clone made with it keeps production's ping URLs, and pings
  production's checks once it runs this release, so scrub it again after
  rolling forward, or remove the URLs on the clone's **Schedule** tab.

### Rolling back past backup holds

From the release after v1.13.0 (#2228), a backup can be
[held before an editor operation](backups.md#backups-held-before-an-editor-operation):
a row in `backup_operation_holds`, and a `.keep` with a token of its own once
the operation is claimed. The `add_backup_operation_holds` migration adds
the table and is expand-only. **Nothing starts a hold in this release**, so
rolling it back needs nothing. The steps below are for rolling back from a
later release that starts them to one without the table. The release that
adds the table already honors every hold, so rolling back to it needs none
of them.

- **During a rolling deploy** or after the rollback, the older release ignores
  the table. Its marker sync removes the holds' `.hold` files, so it and
  `backup.sh` prune a held backup by age unless something else keeps it. Both
  keep a backup that has a `.keep`, which every `running` or
  `operation_failed` hold has unless the override let its operation start
  without one, or its claim stopped before making it. A `ready` hold has none
  until its operation is claimed.
- **Before rolling back**, stop starting these operations, and let the ones
  in progress finish. For every backup in **Held before an editor operation**
  on the Backups page, check for a `kiln-<stamp>.keep` in the directory that
  holds it. Add one with `touch` where there is none and you still need the
  backup. With a "couldn't be read" notice, the strip isn't the whole list.
  Then let the `default` queue drain of
  `KilnCMS.Backups.OperationHoldKeepWorker` jobs (none in `available`,
  `scheduled` or `retryable`). One can wait up to a day while it removes a
  marker, and the older release fails every one left until Oban discards it.
  Then the hold's `.keep` stays.
- **After rolling back**, the older release has no hold badges and no
  **Release**. A hold's `.keep` shows only as a **Recovery point**, and a row
  that is still `operation_failed` can't be released. To let that backup age,
  delete its `.keep` on the host, but only once neither a restore nor the
  operation needs it
  ([Delete a marker a hold left behind](backups.md#delete-a-marker-a-hold-left-behind)).
- **After rolling forward**, the rows apply again: a `ready`, `running` or
  `operation_failed` one keeps its backup if it is still there. The sweeper
  moves the ones whose time has passed, and a platform admin releases the
  failed ones.
- **The older release's staging scrub doesn't purge the table.** A clone made
  with it keeps production's holds, so scrub it again after rolling forward,
  before it takes a backup or anyone opens its Backups page.

**Rolling back past the editor operations that start holds.** The release
after v1.15.1 (#2228 part 3) starts holds from Empty trash and deleting a
form that has submissions, in jobs of a new `backup_operations` Oban queue,
and adds a nullable `operation_ref` column to `backup_operation_holds`
(the `add_backup_operation_hold_operation_ref` migration, expand-only; older
releases ignore it). A hold its job refuses ends as `abandoned`, a status
every release with the table knows. Before rolling back, let that queue
drain (no `KilnCMS.Backups.Before.OperationWorker` job in `available` or
`executing`): an older release has no such queue, so a job left there never
runs, and after rolling forward again one more than 10 minutes old does
nothing. A form whose delete was waiting stays closed to submissions until
an admin opens it again (**Forms → Edit → Active**). Then follow the steps
above.

**Pre-migrate markers** need nothing either. v1.13.0 makes none, never reads
their contents and keeps every `.keep`. A marker from a failed migration stays
until you delete it. A build of `main` from before the holds takes any `.keep`
for an operator's unless its status file recorded it. A marker that such a
build made is still judged by its inode, device and contents after you roll
forward.

### Rolling back past form redirects

From the release after v1.13.0 (#2264), a form can redirect visitors after
they submit it. The `add_form_redirects` migration only adds
`forms.redirect_url` and the `site_form_redirects` table.

- **During a rolling deploy**, v1.13.0 nodes ignore redirects and show the
  success message. Update every node before setting a redirect.
- **After rolling back the app**, v1.13.0 still shows success messages. It
  keeps the column and the list, so after you upgrade again, Kiln checks the
  saved redirects before using them. Don't rely on visitors reaching a
  redirect page while v1.13.0 is running.
- **Don't roll back the migration if you want to keep these settings.** Its
  `down` deletes every saved redirect and every site's list.
- **Neither kind of rollback reopens an inactive form.**

We didn't test the two releases running together. On a database with this
migration, v1.13.0's 530 form and org-settings tests passed. See the
[forms guide](forms.md#before-you-upgrade-or-roll-back-form-redirects).

### Rolling back past platform notices

From the release after v1.13.0 (#2811, #3487), turning off a platform alert
kind and signing out everyone on every site each write a platform notice: a
`security_alert_dispatches` row on the channel `platform_notice`, which the
alert trigger delivers within a minute. v1.13.0 cannot load that row. Its
trigger schedules it anyway and fails every attempt, re-queued for as long
as the row is under a day old, and never sends it. No migration is
involved.

- **During a rolling deploy**, a node on the new release delivers a pending
  notice; a v1.13.0 node's job fails until it does. Late, never lost.
- **Before rolling back**, on a node still on the new release, drain them
  (#3509):

  ```bash
  bin/kiln_cms rpc 'KilnCMS.Release.drain_platform_notices(dry_run: true)'
  bin/kiln_cms rpc 'KilnCMS.Release.drain_platform_notices()'
  ```

  and run the second command again as the last step before the last new
  node stops. It exits `1` when a notice could not be delivered, so
  `... && deploy` stops there, and `1` under `eval` too. The steps, the
  report's lines and the errors are in
  [Drain platform notices before rolling back](security-alerts.md#drain-platform-notices-before-rolling-back).
- **After rolling back**, delivered notices' bell rows render through
  v1.13.0's fallbacks, and a notice the drain could not deliver is lost.
  To stop v1.13.0's retries of those, mark them failed with the SQL in
  [For operators](security-alerts.md#for-operators). Marking one failed
  before the rollback also stops the drain sending it.

### Rolling back past a new backup step

Releases since #2225 recognise a backup step they don't have, and refuse it.
v1.18.0 is the first to queue such steps: every step of an
[encrypted backup](#rolling-back-past-encrypted-backups) after its start.
Rolling back is safe for backups, with one pause to expect: a backup that
was on such a step when the last new node stopped holds the backup lock for about an hour, while its step job
waits on each attempt for a node that knows the step and then cancels
itself ([above](#new-values-in-an-atom-column)). Backups requested or
scheduled meanwhile queue behind it, and the next one starts once the reap
releases the lock.

- **To avoid the pause,** let a running backup finish, or cancel it on the
  Backups page, before the last new node stops.
- **After rolling back**, that backup's History row reads `Running` until
  the stale-run check fails it, 2 h 15 min after its last update, and its
  work directory is left as the newer release wrote it. The strip shows
  "Working" while the lock is held.

### Rolling back past encrypted backups

From v1.18.0 (#3824), a backup is encrypted when it is written, if
`BACKUP_ENCRYPTION_KEY`, `BACKUP_ENCRYPTION_RECIPIENT` or a `_FILE` twin is
set. v1.17 reads and checks those variables but never applies them. No
migration is involved.

- **During a rolling deploy**, a node on v1.17 writes the backups it starts or
  resumes itself in plaintext. It refuses the later steps of a backup that a
  v1.18 node started encrypted, and never finishes one in plaintext. Set the
  variables only once every node runs v1.18.
- **Before rolling back**, let a running backup finish, or cancel it.
- **After rolling back**, new in-app backups are plaintext even with the
  variables set; only **Backups → Settings** says so ("Not applied to backups
  yet"). Don't resume an encrypted backup there.
  v1.17's `restore.sh`, `backup.sh verify`, `bin/backup verify` and
  `bin/backup preflight` decrypt the encrypted ones.

The steps are in
[Roll back to a release that writes plaintext backups](backups.md#roll-back-to-a-release-that-writes-plaintext-backups).

### Rolling back past API keys bound to networks

From v1.18.0 (#2494), an API key can be bound to its own addresses and
ranges, in `api_keys.allowed_cidrs`. v1.17 doesn't read the column, so
**a bound key works from anywhere** on a v1.17 node, during a rolling deploy
and after a rollback. If the binding matters, bind keys only once every node
runs v1.18, and revoke the bound ones on **Operations → API keys** before you
roll back.

### Rolling back past page checks

From v1.18.0 (#3951), Kiln can request a consumer's page after its webhook is
acknowledged. The checks are rows in `readback_checks`, and their jobs run on
a new `readback` queue. Nothing needs doing before a rollback: v1.17 ignores
the tables and doesn't poll the queue, so checks stop where they are. After
rolling forward, the sweep picks them up again, and a check whose webhook was
acknowledged more than a day before is settled without another look.

### Rolling back past form mail without the answers

From the release after v1.18.1 (#3826), a form's notification can hold only a
link to its entries, in `forms.notify_contents`. That is the default under
`KILN_CRYPTO_PROFILE=pq_required`. An earlier release doesn't read the column,
so **it mails the submitted answers for every form that has a Notify email**.
The `add_form_notify_contents` migration adds one `NOT NULL` column with a
default, which an earlier release can write beside.

- **During a rolling deploy**, a notification that a node on the earlier
  release picks up holds the answers, whatever the form says. Don't rely on
  the link until every node runs the new release. A form duplicated on an
  earlier node starts on the installation's default, not on the original's
  choice.
- **Before rolling back**, clear **Notify email** on each form whose answers
  must not be mailed, and keep a note of the address. That covers mail that is
  queued or retrying as well: each release reads the address when it sends,
  and sends nothing when there is none. Letting the `mail` queue drain first
  delivers the waiting mail as links, but doesn't cover submissions that
  arrive after the rollback. To list the forms, on every site:

  ```sql
  SELECT o.slug AS site, f.id, f.name, f.notify_email, f.notify_contents
  FROM forms f JOIN organizations o ON o.id = f.org_id
  WHERE f.notify_email <> '' AND f.notify_contents <> 'include'
  ORDER BY o.slug, f.name;
  ```

  Under `pq_required`, every form listed mails only a link today. Under
  `pq_preferred`, those with `default` already mail the answers, so only the
  others matter.
- **After rolling back**, the column stays, so each form's choice applies again
  once you upgrade. Put the addresses back then. Don't roll back the migration
  if you want to keep the choices: its `down` deletes them.

### Rolling back past encrypted webhook URLs

From v1.20.0 (#2794), a webhook endpoint's URL is stored
encrypted, in `webhook_endpoints.url_encrypted`. An earlier release reads only
the plaintext column, `webhook_endpoints.url`. The
`encrypt_webhook_endpoint_urls` migration fills the new column and leaves the
old one, and `KilnCMS.Webhooks.UrlBackfill` empties the old one about ten
minutes after the first new node boots. After that an earlier release finds no
URL: every delivery fails with "blocked webhook URL: must be a valid URL with a
host", and after 10 exhausted deliveries in a row the endpoint is
[auto-disabled](webhooks.md#auto-disable). So **switching the image back is not
enough: run `revert/0` first.**

- **During a rolling deploy**, don't add an endpoint or change one's URL until
  every node runs the new release. A URL saved on a new node is one the old
  nodes can't read. An attempt that runs on an old node fails, and a delivery
  that uses up its attempts there counts toward auto-disable. An endpoint
  saved on an old node works on both. A test ping that a new node queued and an
  old node sends carries a masked `endpoint_url`.
- **When the rolling deploy takes longer than ten minutes**, set
  `config :kiln_cms, :webhook_url_backfill_on_boot, false` in your overlay's
  `config/project.exs` for that release; it is read from the built image, and there is
  no environment variable. Once the last old node has stopped, run the pass
  yourself:

  ```bash
  bin/kiln_cms rpc 'IO.inspect(KilnCMS.Webhooks.UrlBackfill.run())'
  ```

  It prints how many rows it changed, such as
  `%{encrypted: 3, ledger_masked: 0}`, and a second run prints zeros. Until you
  run it, the URLs stay readable in the database. Remove the setting in the next
  build.
- **Before rolling back**, on a node still on the new release, as the last thing
  before you switch the image:

  ```bash
  bin/kiln_cms rpc 'IO.inspect(KilnCMS.Webhooks.UrlBackfill.revert())'
  ```

  It writes each URL back in plaintext, takes the boot job out of the queue and
  prints, say, `%{restored: 3, unreadable: 0}`. An endpoint counted as
  `unreadable` was encrypted under a `SECRET_KEY_BASE` that is gone: enter its
  URL again on the earlier release. Run it also when you roll back within the
  first ten minutes: a URL saved on the new release is already encrypted only.
- **After `revert/0`, save no endpoint's URL and boot no node on the new
  release.** Saving a URL clears that endpoint's plaintext again, and a boot
  queues the job that clears them all ten minutes later. If either happened, run
  `revert/0` again.
- **Leave the migrations in place.** The earlier release ignores the new column.
- **After rolling back**, the delivery log stays masked. The full URLs in it are
  gone, and no release needs them to deliver: a redelivery goes to the endpoint's
  own URL. If you rolled back without `revert/0`, enter each URL again on the earlier
  release and tick **Active**, or roll forward, run it, and roll back again.
  Then [send what was missed](webhooks.md#recover-after-an-auto-disable).
- **After rolling forward**, nothing needs doing. A URL changed on the earlier
  release is the one that counts, and the first boot queues the job again.

**Backups and dumps taken before the upgrade still hold every URL in full**, in
the endpoints and in the delivery log. So do the backup the upgrade takes just
before it migrates, one taken before the job has emptied the plaintext, and one
taken after `revert/0`. Encrypting the database doesn't change
them. Where the URL is the credential and one of them may have been read,
regenerate the URL at the provider and save it on the endpoint
([See or change an endpoint URL](webhooks.md#see-or-change-an-endpoint-url)).

### Account mail that names its account

From v1.11.0 (#3035), account mail
(`KilnCMS.Mail.DeliveryWorker`: password resets, magic links, confirmations,
sign-in unlock links, membership and registration notices, second-factor
notices, sign-in alerts, security alerts, API key reuse alerts) records the
account it is for in a `"user_id"` key, and the worker sends it only while
that account exists, is not erased, and still holds the job's address.
Erasure withholds the account's jobs that have not finished: it removes their
address and message and adds `"withheld": "erased"`. The address and the
sealed message are still written as before, so a release before v1.11.0 can
send a job of the new shape. No migration is involved; the job args are the
contract.

- **From v1.20.0** (#3045), a job without the
  `"user_id"` key is **cancelled, not sent**. Only a release before v1.11.0
  queued such jobs, and they say nothing of who they were for: the account
  may have been erased since. This covers every mail that worker sends, so
  invitations and newsletter confirmations too. The job is listed as a
  delivery failure, badged "not sent", under the domain "unknown" on
  `/editor/mail`, and on the site's `/editor/site-mail` if it was sent for a
  site, with the reason "queued by a release before 1.11". Its address and
  message are dropped from the row, so rolling back afterwards cannot resend
  it either. A job whose `"user_id"` is `null` is mail to an address with no
  account behind it, and is sent as before.
- **Upgrading from a release before v1.11.0**, to have that mail sent:
  - **Step through** a release from v1.12.0 to v1.15.1 first, and let the
    `mail` and `default` queues drain on it. This is the way that works with
    a rolling deploy. Any release from v1.11.0 to v1.19.1 sends these jobs,
    but later ones already cancel other old jobs
    ([workflow and task mail](#rolling-back-past-workflow-and-task-mail-jobs-that-carry-ids),
    which also says what to do before v1.10.0).
  - Or **stop all traffic**, leave an old node running until the `mail` queue
    is drained, stop it, and only then start the new release. Draining while
    old nodes still serve does not help: they keep queuing the old shape.
- **Upgrading from v1.11.0 or later**, run the check below too. Old jobs are
  only expected where the `mail` queue was paused for a long time, or after
  restoring a backup taken before v1.11.0.
- **The check must return 0 before the first new node starts**, and again
  before an older node starts when you roll back:

  ```sql
  SELECT count(*) FROM oban_jobs
  WHERE worker = 'KilnCMS.Mail.DeliveryWorker'
    AND NOT args ? 'user_id' AND NOT args ? 'withheld'
    AND state IN ('available', 'scheduled', 'retryable', 'executing', 'suspended');
  ```

  Every release from v1.11.0 to v1.19.1 still sends these jobs without
  checking the account, and erasure on the new release no longer withholds
  them. So while both run, or after a rollback, **an older node can mail
  someone the new release has erased**. If the count isn't 0, let the queue
  drain (resume it if it is paused). To have the jobs cancelled rather than
  sent, stop every older node before the first new one starts.
- **To find what was not sent** after the upgrade:

  ```sql
  SELECT id, args->>'org_id' AS org_id, inserted_at,
         coalesce(cancelled_at, discarded_at) AS ended_at
  FROM oban_jobs
  WHERE worker = 'KilnCMS.Mail.DeliveryWorker'
    AND args @> '{"unsent": true}';
  ```

  The row no longer says who the mail was for or what it was. People ask for
  a new sign-in or reset link themselves; resend a pending invitation on
  **Team** (`/editor/team`). The Pruner deletes the row 7 days after the job
  ended.

  Two rare cases. If an older node was lost after it sent such a mail but
  before it dropped the message, the new release lists that mail as not sent,
  although it went out. And dropping the address and message is best-effort:
  if that update fails, the log says "Could not drop the private arguments",
  both stay in the cancelled row until the Pruner deletes it, and the job is
  missing from this list and from `/editor/site-mail`.
- **An overlay or plugin that inserts `KilnCMS.Mail.DeliveryWorker` jobs
  itself** must queue its mail with `KilnCMS.Mail.enqueue!/2` instead, which
  always writes the `"user_id"` key. Without the key its mail is cancelled.
- **While nodes of a release before v1.11.0 run** (stepping up from one, or
  after rolling back to one), they send a new-shape job without the account
  check, as they sent every account mail before. An erasure in that time can
  miss mail. The gap closes when the last of them stops.
- **A withheld job that such a node picks up** finds no message and is
  canceled with "message no longer available: the job carries no subject or
  body". Nothing is delivered. It shows as a delivery failure on
  `/editor/mail` under the domain "unknown" until the Pruner deletes the row,
  7 days later.

### Rolling back after a database restore

No schema change; a normal rollback needs nothing beyond the usual. After
any restore from a backup, snapshot or point-in-time recovery, after a
failover that may have lost recent writes, or if token rows may have been
deleted or lost, do this before the first earlier node starts:

1. Set a new, non-blank `TOKEN_SIGNING_SECRET` on every node at once, and
   keep `SECRET_KEY_BASE` as it is
   ([secrets-rotation.md](secrets-rotation.md)). This signs everyone out.
   If you don't know the database's history, do it anyway.
2. Keep the new value for at least the longest token lifetime your site
   uses (30 days for remember-me cookies by default).
3. Wait five minutes after the last node of this release stops before an
   earlier one serves sign-ins.

Keep using this release's `scripts/restore.sh` for restores, whichever
release the app runs. For a restore made with another copy, stop every node
and run `restore.sh end-access` on that database before reopening.

**Never serve a database with held accounts from a release older than the
hold (v1.14.1 or earlier).** `restore.sh db`, `drill` and `end-access` hold
every staff account but one admin by writing a marker into its password hash
and deleting its passkeys
([what a restore ends](backups.md#what-a-database-restore-ends-and-what-it-does-not)).
An older release refuses a held account's password, because the marker is
not a password hash, and finds no passkey, but nothing else: it still
accepts the account's magic links, password-reset links and single sign-on,
so a held editor or admin can sign in through any of those. It has no page
to approve a held account either. A held account's wrong password also
fails faster there than a real one does, which tells anyone timing the
sign-in page that the account is held. So to roll back to an older release
around a restore:

1. Restore with `RESTORE_KEEP_ACCOUNTS=1` in place of `RESTORE_KEEP_ADMIN`
   ([Restore without holding accounts](backups.md#restore-without-holding-accounts)),
   with this release's `restore.sh`. Expect
   `KILN_RESTORE_ACCESS_STATUS=ended-and-checked-accounts-kept`.
2. Review the accounts by hand before reopening, as that section lists:
   nothing was held, so everyone who could sign in at the time of the backup
   can sign in again.

A database this release already served after a held restore still has its
unapproved accounts held. Approve or delete them on this release before you
roll back. If you can't, restore again with `RESTORE_KEEP_ACCOUNTS=1`.
`end-access` with `RESTORE_KEEP_ACCOUNTS=1` doesn't lift a hold: it holds
nobody new, and leaves held accounts held.

**After a break-in, or after removing someone's access, wait 24 hours if a
node ran v1.13.x or earlier.** Collaborative-editing tokens created by those
releases aren't tied to a session, and this release still accepts them for up
to 24 hours after they were created (#2490). Ending sessions doesn't stop
them, and neither does a new `TOKEN_SIGNING_SECRET`: they're signed with
`SECRET_KEY_BASE`, which a restore keeps. So if you restore because of a
break-in, or after taking someone's access away, keep the site closed until
24 hours after the last node of v1.13.x or earlier stopped. You don't need to
wait for a routine restore, or if every node already ran this release.

### What zero-downtime does and does not cover

The policy makes the **schema** safe for two releases at once. Kiln's boot
and probes already handle the rest of an ordinary rolling deploy
([`deploy.md`](deploy.md), "What happens at boot" and "Health endpoints"):

- **Migrate on boot, serialised.** Every node runs `bin/migrate` before it
  serves. `Ecto.Migrator` holds a lock on `schema_migrations`, so the first
  new node migrates and the rest wait. The lock does not block the old
  release's queries.
- **Readiness.** `/live` only answers once `bin/migrate` has finished and
  the endpoint is up, and `/up` also requires the database. Pointing the
  load balancer's readiness check at `/up` keeps a new node out of rotation
  until it can serve.
- **Graceful drain on `SIGTERM`.** The release stops its listener and gives
  in-flight HTTP requests up to 15 s to finish (Bandit/Thousand Island's
  `shutdown_timeout` default). Running Oban jobs get Oban's 15 s
  `shutdown_grace_period`.

It does **not** cover:

- **LiveView and WebSocket sessions.** They are disconnected when their node
  stops, and the client reconnects to a new node, which remounts the view.
  LiveView's form recovery re-sends a form that has `phx-change`, and an open
  GraphQL subscription must resubscribe. The content editor puts unsaved text
  back, and says what it could not restore
  ([working-copy.md](working-copy.md#when-your-connection-drops-while-you-are-editing)).
- **A job that outlives the grace period, until it is rescued.** Oban kills
  it and leaves the row in `executing`. `Oban.Lifeline` moves it back to
  `available` (or `discarded` once its attempts are spent) after
  `KILN_OBAN_RESCUE_AFTER_MINUTES`, 180 by default, so the job runs again
  from the start, not where it stopped. Which jobs are safe to re-run is in
  [Jobs interrupted by a deploy](deploy.md#jobs-interrupted-by-a-deploy).
- **Readiness does not flip before shutdown.** `/up` keeps answering 200
  until the listener closes, so the load balancer should stop routing on
  its own deregistration (Kubernetes removes the pod from the Service
  endpoints on termination, but in parallel with the `SIGTERM`). A short
  `preStop` sleep closes that race.
- **Lock waits.** Kiln sets no `lock_timeout`, so a migration's
  `ALTER TABLE` waits behind a long-running query, and every query on that
  table queues behind the waiting migration. Deploy outside a heavy
  export or report.
- **A release that skips one.** Expand/contract assumes each release is
  deployed in turn. Jumping from N-1 to N+1 runs N's expand and N+1's
  contract in one boot while N-1 nodes are still serving. Deploy each
  minor in sequence, or accept a short outage and stop the old nodes first.
- **New values in an atom column.** No migration, so the check passes, but
  the old release's nodes fail to read a row the new ones wrote with a value
  they do not know, unless the column was already `KilnCMS.Types.KnownAtom`
  in the old release. See
  [New values in an atom column](#new-values-in-an-atom-column). A row
  only the new release can deliver is lost if it is still pending when the
  last new node stops: platform notices need draining before a rollback to
  v1.13.0
  ([Rolling back past platform notices](#rolling-back-past-platform-notices)).
- **Rate-limit budgets that change their keys.** From the release after
  v1.13.0 (#3501), every `throttle_counters` row is keyed by an HMAC under
  a key derived from `SECRET_KEY_BASE` instead of a plain SHA-256. While
  nodes on v1.13 and on the new release run side by side, each counts the
  same client, account or site on its own row, so every budget there (the
  sign-in and second-factor budgets, the mail and alert windows, the
  credential rate limits, the challenge gate, the scanner guard) can admit
  up to twice its limit for each window the mixed period covers, and the
  failed-sign-in alert tally can fire late or not at all for one window.
  Nothing needs doing, and the old rows lapse on their own: the extra budget
  ends one window of the longest budget (6 hours) after the last old node
  stops. Rolling back splits them the same way once more. Rotating
  `SECRET_KEY_BASE` across nodes one at a time does the same
  ([Secrets rotation](secrets-rotation.md#secret_key_base)).
- **Single-instance deployments.** One container on one host (the Compose
  reference deployment, or a platform with a disk attached) has no second
  node to serve while the new one boots, so it drops traffic for the length
  of the boot however compatible the migration is. That boot includes the
  [database backup](deploy.md#the-backup-before-migrations) taken when a
  migration is pending, so the gap grows with the database. On one node
  nothing splits: stopping the old release and starting the new one starts
  every rate-limit budget, failed-sign-in tally and sign-in pause again
  once, at the restart.

## Build stamping

The release workflow already does this for the published core image — this is
the recipe for building one yourself: locally, or for an overlay (which is the
only way to get a `PROJECT=` image, since the published one is deliberately
project-agnostic).

Build with the commit and date recorded, so a deployed instance can say exactly
what it is on `/editor/system`:

```bash
docker build \
  --build-arg GIT_SHA="$(git rev-parse HEAD)" \
  --build-arg BUILD_DATE="$(date -u +%Y-%m-%dT%H:%M:%SZ)" \
  -t kiln:vX.Y.Z .
```

Without them the image still boots and reports its version; it just can't name
the commit, which is the first thing you want when a deploy misbehaves. When
`GIT_SHA` is unset the Dockerfile falls back to a `SOURCE_COMMIT` build arg,
which Coolify passes when its **Include Source Commit in Build** setting is on.
