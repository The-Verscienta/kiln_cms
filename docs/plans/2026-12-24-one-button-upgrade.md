# Plan: one-button upgrades and automatic security patches

**Status: implementation underway.** Upgrade requests and reports (#4066)
and the updater endpoints (#4072) have landed.

Written 2026-12-24, against `main` at 0ba084cfe (after v1.18.1). Like the
other pages in `docs/plans/`, this is a plan and not a status board. Where it
and the issues disagree, the issues win.

The choice behind the design is argued in
[ADR 0121](../decisions/0121-a-running-kiln-only-asks-for-an-upgrade-and-an-updater-outside-it-verifies-the-signed-release-and-swaps-the-image.md).
Read that first if you want to know why the app does not upgrade itself.

## Summary

Two things are wanted:

- **A button.** A platform admin on the System page presses "Upgrade to
  1.18.2" (or 1.19.0) and the site moves to it, with a backup first and a
  rollback where one is safe.
- **Automatic security patches.** A site whose operator opted in receives a
  security patch within hours of its release, with nobody pressing anything.

Both are feasible. They share one mechanism: **the app records a request, and
a small updater outside the app verifies the release's signature and swaps
the image.** The app never gets the power to change what runs.

The work is four stages. Each ships on its own and is useful without the
next.

| Stage | What ships | Who benefits | Size |
|---|---|---|---|
| 1 | Signed release images, a signed release manifest, and a protected release path | Every operator, even with no updater: an image can be verified | Medium |
| 2 | The updater for the reference Compose stack, and the button | Self-hosted Compose sites that run the published image | Large |
| 3 | Opt-in automatic security patches | The same sites, unattended | Medium |
| 4 | Managed platforms, Fly first, and a pull-request bot for projects that build their own image | Everyone else | Medium, per platform |

**Who this does not reach.** The updater upgrades only a site that runs the
published image. The reference Compose stack builds its image locally by
default (`KILN_IMAGE` defaults to `kiln:local`), and overlay projects and
`KILN_ML=1` builds always do. A locally built core site can switch to the
published image once and then use the button. Overlay and ML sites cannot,
because the published image is the lean core and would remove their compiled
content types; they get the pull-request bot in stage 4.

## What exists today

The plan builds on these and changes none of their behaviour.

- **Knowing a release exists.** `Kiln.Updates` compares the running version
  with the release feed on kilncms.dev, and asks GitHub only when the feed
  *fails*. `Kiln.SecurityNotices` fetches published security notices, and
  `Kiln.SecurityNotices.Core` matches them to the running version
  ([ADR 0117](../decisions/0117-a-security-notice-matches-on-its-affected-range-alone-and-patched-versions-are-only-displayed.md)).
  Both are shown to platform admins in `KilnCMSWeb.SystemLive` and on the
  Security posture page.
- **Publishing a release.** `release.yml` builds and pushes
  `ghcr.io/the-verscienta/kiln_cms` on any `v*.*.*` tag, release candidates
  included, for `linux/amd64`, with an exact tag and the floating `1` and
  `latest`. `publish-releases.yml` and `scripts/publish_releases.exs` put
  each final release on kilncms.dev as a `release` entry.
  `publish-security.yml` does the same for advisories.
- **Applying a release.** The image's `CMD` runs `bin/migrate` and then
  `bin/server`. `KilnCMS.Release.migrate/1` takes a database backup into
  `BACKUP_DIR` before any pending migration and stops the boot if the backup
  fails ([The backup before migrations](../deploy.md#the-backup-before-migrations)).
- **Migrations that tolerate the previous release.** New migrations may not
  remove anything the previous release reads, and `mix kiln.migrations.check`
  enforces it per pull request
  ([Migrations: expand, migrate, contract](../releasing.md#migrations-expand-migrate-contract)).
  This is necessary for an image rollback and not sufficient: see
  "Rollback" below.
- **Health probes.** `/live`, `/up` and `/ready`, all public, none of which
  reports a version
  ([Health endpoints](../deploy.md#health-endpoints--live-vs-up)).
- **Upgrade rehearsal.** `upgrade-rehearsal.yml` rehearses the overlay
  project path (`mix kiln.update`) every week. Nothing rehearses the image
  path.

What is missing:

- The release image carries no signature, provenance or SBOM
  ([#3909](https://github.com/The-Verscienta/kiln_cms/issues/3909), open).
- No ruleset restricts who can create a version tag. The repository's two
  rulesets cover the `main` branch only.
- Nothing machine-readable says whether a release is a security fix, needs
  operator action, or can be rolled back.
- Nothing swaps the image. On the Compose stack, a failed health check only
  marks the container unhealthy.

## Out of scope

- **Kubernetes, Swarm and other orchestrators.** They get the signature and
  the manifest from stage 1 and a documented way to verify both with their
  own tooling. Kiln ships no operator or controller.
- **Zero-downtime upgrades on a single node.** A Compose site restarts, and
  the boot includes the backup and the migrations. The updater makes that
  short and safe; it does not remove it.
- **Major versions.** A major upgrade always needs a person.
- **Skipping a minor.** The button and the updater go to a newer patch of the
  running minor, or to the next minor, and no further in one step.
  Expand/contract assumes each release is deployed in turn
  ([What zero-downtime does and does not cover](../releasing.md#what-zero-downtime-does-and-does-not-cover)).
- **Plugins.** Upgrading installed plugins is a separate problem with its own
  trust question ([#2569](https://github.com/The-Verscienta/kiln_cms/issues/2569)).
- **Hot code upgrades.** Rejected in the ADR.

## The shared design

### The release manifest

A JSON document attached to the image digest as a signed attestation. It is
the only thing the updater believes about a release. There is one manifest
per digest, issued when the release is published and never re-issued; the
updater refuses a digest that carries two, so a registry cannot replay an
older, more permissive one.

```json
{
  "version": "1.18.2",
  "released_at": "2027-01-06T14:00:00Z",
  "security": {
    "fix": true,
    "advisories": ["GHSA-xxxx-xxxx-xxxx"]
  },
  "auto_apply": {
    "from": ">= 1.18.0 and < 1.18.2",
    "not_before": "2027-01-06T20:00:00Z"
  },
  "rollback_to": ">= 1.18.0 and < 1.18.2",
  "operator_action": [
    {"since": "1.18.1", "summary": "Add the readback queue if you keep your own Oban queues list"}
  ],
  "notes_url": "https://kilncms.dev/releases/v1-18-2"
}
```

- `auto_apply.from` is the range of running versions this release may be
  applied to with nobody present. Absent means never.
- `auto_apply.not_before` is the delay: the release spreads automatically
  only after this time. Because the manifest is never re-issued, the delay
  is chosen at release. An advisory already being exploited gets a short one
  then.
- `rollback_to` is the range of versions the updater may return to by
  swapping the image back. **A person writes it**, from the release's
  "Rolling back past" notes. It defaults to empty. See "Rollback".
- `operator_action` lists what an operator must do beyond swapping the
  image: a new required environment variable, a new Oban queue for a
  deployment that keeps its own `queues:` list, a reindex. It is
  **cumulative**: every entry since the first release of the previous minor,
  each with the version that introduced it. The updater considers the
  entries newer than the running version. Any such entry blocks automatic
  application and makes the button ask for an acknowledgement.

What can be generated is generated: the version, the dates, the advisories
(from the data `scripts/publish_security.exs` reads). The rest is explicit.
`operator_action` cannot be derived from the changelog having an
`### Upgrade notes` section, because every recent release has one, patches
included. It comes from a marker the release's author puts on the notes that
really require action. A missing `rollback_to` means no automatic rollback,
and a minor with no `operator_action` decision fails the manifest task, so a
forgotten field makes the updater more careful and never less.

### Rollback

Swapping the image back is safe in two cases only:

1. **The new image failed before any migration ran.** The pre-migrate backup
   failed, or the image did not start. Nothing in the database changed. The
   updater tells this from the boot's own log lines (`Pre-migrate backup
   FAILED`, and whether a migration line followed). Always allowed.
2. **The manifest's `rollback_to` covers the version that was running.**

Everything else stops and reports, with the restore runbook's command. The
updater never restores a database on its own.

`rollback_to` is not derivable from migrations. `docs/releasing.md` has about
twenty "Rolling back past" sections for hazards no migration shows: a new
value in an atom column, job arguments an older release cannot run, and
security controls a rollback silently drops (on the release before API keys
could be bound to a network, a bound key works from anywhere). For a patch
release under the rule in "Decisions made" the range is normally the whole
patch line. For a minor it is normally empty.

### The upgrade request

An Ash resource, installation-wide and not tenant-scoped, in the app's
database.

- Fields: target version, when, state (`pending`, `claimed`, `cancelled`,
  `expired`, `closed`), an expiry time, timestamps. Who asked is in the
  security event and not on the row, so the row has no reference to a user
  (as backup runs and holds have none).
- It names a version and nothing else. No image reference, digest or URL.
  The version is a final `X.Y.Z` and is checked strictly: the updater will
  put it in an image reference.
- At most one is open at a time. A `pending` request expires after an hour
  (a setting, because a scheduled workflow in stage 4 is often late), and a
  `claimed` one after a fixed two hours, so neither a forgotten wish nor a
  stuck one stays open. The expiry is a stored time. A read compares it with
  the database's clock and writes nothing; create, claim and cancel lock the
  open row and judge it as locked, and create marks a timed-out row
  `expired` before it inserts. A periodic sweep only tidies and records the
  event.
- A claim carries a random id from the updater. The same id again gets the
  same answer, so a lost response does not strand the updater; another id is
  refused.
- `closed` is set by the updater's terminal report (`upgraded`, `refused`,
  `failed`, `rolled_back`), so a five-minute upgrade does not hold the slot
  for two hours. A refusal closes a pending request at once. Only the
  credential that claimed a request can close it. This is the one thing a
  report decides; everything else about a report is display.
- Policies: a platform admin creates and cancels; the updater's credential
  reads the open one and claims it; nobody else reads it. Every change is a
  security event, and no poll is.

A second resource, the **upgrade report**, is what the updater writes: what
it did or refused, for which version, when, and a reason from a fixed list.
Reports are for display, with the one exception above: a terminal report
closes the request it names. So a forged report (by a stolen credential, or
by an admin who minted one) changes a page and can swallow a button press,
and nothing else. A report that names a request already expired, cancelled
or closed is still stored: a large database can outlast the budget, and the
page must not say "expired" on a site that upgraded. Outcomes and reasons
are stored as known atoms. A value this release does not know is accepted
and stored as "unknown" (an outcome) or "other" (a reason), and the name
itself is not kept, because the updater and the app are different versions
by design and a report must never be refused for it. An unknown outcome
closes nothing. The JSON is versioned and additive-only. A report carries no log lines: container output can hold secrets, so it
stays in the updater's log on the host.

Automatic patches do not use the request. The updater applies them on its
own evidence and writes a report afterwards. An open request, or an app that
is down or lying, cannot hold a security patch back.

Additive migrations only: two new tables.

### The updater's credential

It can read and claim the open request and write reports, and nothing else.
It is a credential of its own, not a scope on the API keys (decided
2026-12-24). An API key signs in as its owner, and the content policies do
not refuse a read by scope, so a scope that signs in would read everything a
platform admin can. A scope that signs in as nothing and is looked up by a
dedicated plug would work, but it splits the list of scopes on the most
sensitive resource and gives the credential an owner it does not have. The
separate credential resolves to an actor that is not a user, with no `id`
and no `role`, which no existing policy admits. It keeps what the API keys
have: hash-only storage, a token shown once, binding to networks, revocation
by a restore, and purging from a staging copy. Its token does not start with
`kiln_`, and its routes have a pipeline of their own.

### The updater

One flow, of which only the last step differs by deployment.

1. **Identify what is running.** Read the running container's image digest
   from the container runtime (or the platform's API), verify its signature
   and read its manifest. That is the running version. If the running image
   is not a signed release of the configured repository, stop: this site is
   not upgradable this way. The app is never asked what version it is.
2. **Discover.** Read the app's open request, if any. List candidate
   versions from two places and take the union: the release feed, and the
   registry's own tag list. The feed alone can be stale or edited, and
   `releases/latest` on GitHub cannot see a patch for the previous minor.
   When the two disagree the updater reports it.
3. **Verify.** Resolve the candidate to a digest. Check the Sigstore
   signature against the configured repository's release workflow, on a
   final version tag (never a pre-release), with the extra claim stage 1
   settles. Fetch the manifest and check its version is the candidate's.
   Check for a signed withdrawal.
4. **Decide.** Run the policy with the two manifests, the operator's
   settings and the wish. A refusal is reported with its reason.
5. **Swap.** Deploy the digest, wait for the new node, roll back if allowed
   and needed, report.

**The policy is Kiln code.** Step 4 is an Elixir command shipped in the
image and run from the *currently running, already verified* image, with no
network and no access to the site's secrets. It does the semver ranges, the
manifest validation and the rules. It is tested in ExUnit like any other
module. The shell script around it only pulls, runs `cosign`, and swaps.
Consequence: the first release that contains the command is the oldest
version the updater can upgrade *from*.

Configuration lives with the updater, never in the app: the trusted
repository, whether automatic patches are on, the maintenance window,
whether the self-refresh is on.

## Stage 1: signed images, the manifest, and a protected release path

Goal: any operator can prove an image came from a release, and a program can
read what the release needs. This closes most of
[#3909](https://github.com/The-Verscienta/kiln_cms/issues/3909) and should be
done as that issue.

Work:

1. **Settle the trust root first.** An approval on the publishing job does
   not protect it alone: the workflow that runs for a tag is whatever the
   tagged commit contains, so someone who can push a `v*` tag can tag a
   commit whose workflow has no approval and still get a certificate naming
   `release.yml`. Find out which signed claim the updater can require that a
   tag pusher cannot forge (the certificate's environment claim, if there is
   one, or the provenance's commit being on `main` or a release branch).
   This is unverified and decides the verification command everything else
   uses.
2. Add a tag ruleset restricting who can create and move `v*` tags.
3. Put the publishing job behind a `release` environment with the owner as
   required reviewer.
4. In `release.yml`, sign the pushed digest with cosign keyless (GitHub
   OIDC), and attach build provenance and an SBOM. The job needs
   `id-token: write` and `attestations: write`, as `release-clients.yml`
   already has for the Hex and npm packages. Release candidates are built by
   the same workflow and will be signed too; the updater refuses them by
   version.
5. Add a task that builds the manifest for a tag (`mix kiln.release.manifest`,
   name to be settled) from the generated parts and the explicit fields, and
   a step in `release.yml` that attests it to the digest. The task fails a
   minor that has made no `operator_action` decision.
6. Add a release-time migration check for patch releases: run
   `mix kiln.migrations.check` against the line's previous tag, with a new
   flag that also refuses statements excused by `kiln:contract-ok`. The
   per-PR check cannot do this, because no pull request knows the next
   release is a patch, and a cherry-picked migration is not "added" against
   a backport branch's base.
7. A workflow that attests a **withdrawal** to a digest, behind the same
   approval. Stage 3 reads it; it is cheap to add with the rest.
8. Show "security fix" beside a release on the System page, from fields
   `scripts/publish_releases.exs` adds to the `release` entries. This is
   unsigned display, kept visibly apart from anything the updater decides
   on.
9. Document verification in `docs/deploy.md`: the one `cosign verify`
   command, and what a Kubernetes admission policy would check.
10. Update `docs/releasing.md`: the manifest fields join the release
    checklist; "a patch release carries no contract-phase migration" becomes
    a rule; patch releases for the previous minor get a manifest too.
11. Sign and attest the current release of each supported line once, so
    stage 2 has versions to start from. This is the first and only manifest
    for those digests.

Done when: a fresh machine can verify the newest image and read its manifest
with documented commands; a tag pushed by an account outside the ruleset
publishes nothing the verification accepts; CI fails a release whose manifest
cannot be built.

A limit to state plainly: the image is `linux/amd64` only. The updater on an
arm64 host has nothing to pull and must say so.

## Stage 2: the Compose updater and the button

Goal: on the reference stack (`docker-compose.prod.yml`), a platform admin
presses a button and the site upgrades.

### Moving to the published image

The guide's first step, for a site that built `kiln:local`: set `KILN_IMAGE`
to the published image at the same version by digest, and restart. The
updater's first check then passes. A site with an overlay or an ML build is
told it cannot and is pointed at stage 4's pull-request workflow.

### The updater on a host

A script in `scripts/` (working name `kiln-updater.sh`), run by a systemd
timer or cron on the host, the same way `scripts/backup.sh` is. It needs
`docker`, `cosign`, `curl` and `jq`. It is not a container and does not
listen on anything. It follows the portable-shell rules the backup scripts
follow (bash 3.2 and 5, GNU and BSD tools). It holds no policy.

A container variant follows once the script has shipped: the same script in
a small image of its own, with the Docker socket mounted. It joins no
network the app is on, publishes no port, and reaches the app only through
its public address. The guide says that it is root on the host in all but
name, and leads with the script.

The swap, on Compose:

1. Check before touching anything: the request is still open (for a button
   press), `BACKUP_DIR` is on a persistent volume, there is disk room for
   the image and the dump, no backup or restore is running, and the stack is
   one node.
2. Pull the image by digest.
3. Record the running digest as the rollback target.
4. Rewrite `KILN_IMAGE` in the stack's own env file (`.env.prod`)
   atomically. Compose interpolates the image only from the file passed as
   `--env-file`, so a separate updater-owned file would be ignored by the
   documented manual `up -d`, which would then quietly return the site to
   the old image across its migrations.
5. `docker compose up -d --no-build --pull never app`. The service has a
   `build:` block, and without these flags a missing image falls through to
   a local build.
6. Wait until the running container's image digest is the target and `/up`
   answers 200, within a budget that covers the dump (see "Boot time grows
   with the database" in the deploy guide). The version is confirmed from
   the digest, not from anything the app says.
7. If the boot fails, stop the container first. The service is
   `restart: unless-stopped` and its command is `migrate && server`, so a
   failed pre-migrate backup would otherwise loop and dump again each time.
   Then apply the rollback rule above, and report.
8. After a success, refresh the updater itself and the host's copies of
   `backup.sh` and `restore.sh`, extracted from the verified image and never
   from a running container. Stale host copies are a known problem
   ([Upgrading a deployment](../deploy.md#upgrading-a-deployment)). The
   operator can turn this off.

The updater keeps its own log and state on the host, because the app is down
for part of the run.

A failure the pre-flight should catch rather than meet: an external Postgres
newer than the image's `pg_dump`, which fails the pre-migrate backup.

### In the app

1. The request and report resources, their code interfaces and policies, and
   the updater's credential.
2. The policy command (above) and its tests.
3. Two JSON endpoints for the updater: read and claim the open request;
   write a report. Rate limited, reachable with the updater's credential
   only.
4. `KilnCMSWeb.SystemLive`:
   - With no report seen recently, the page is what it is today, plus a
     short "Set up one-button upgrades" link to the guide.
   - With a live updater and a newer release in reach (a newer patch, or the
     next minor): the release's highlights, upgrade notes and breaking
     changes, then the button. If the updater reported operator actions for
     the step, a checkbox per action first. If it reported that no automatic
     rollback is possible, the page says so before the press.
   - A release beyond reach (two minors ahead, or a major) shows the path
     and no button.
   - While a request is open: its state, and a Cancel button until the
     updater claims it.
   - Afterwards: the latest report.
   - With `KILN_UPDATE_CHECK=false` the app asks nothing itself, and the
     page shows what the updater reported as available.
5. Mail to platform admins on success, failure and rollback, through the
   existing security alerts.
6. Strings in English, Spanish and French, as for every admin page.

### Documentation

A guide (`docs/upgrading.md`, or a section of `docs/deploy.md`): moving to
the published image, installing the updater, the timer unit, creating the
credential, what the button does, what a rollback is and is not, and how to
remove the updater. A `docs/environment-variables.md` entry for each new
setting. Changelog and What's new entries.

### Tests

- The request's policies and states, including two admins pressing at once,
  an expired request and a stuck claim.
- The policy command in ExUnit: downgrade, pre-release, skipped minor,
  major, a manifest whose version differs, two manifests on one digest, a
  withdrawn release, each `operator_action` and `rollback_to` case.
- The script against a local registry in CI: a good upgrade, an unsigned
  image, an image signed by another repository, a boot that fails before
  migrations and one that fails after, with and without an allowed rollback,
  a manual `up -d` after an upgrade.
- An end-to-end job that upgrades a Compose stack from the previous release
  to the candidate with the updater. This is the image-path rehearsal that
  does not exist today.

Done when: the end-to-end job is green, the guide has been followed on a
clean host by someone who did not write it, and kilncms.dev upgrades itself
with the button for one release.

## Stage 3: automatic security patches

Goal: an opted-in site applies a security patch with nobody present.

Work:

1. A timer mode in the updater. On each run it looks for the newest patch in
   the running minor line, from the feed and the registry's tags together.
   That covers the previous minor during its 90-day security window, which
   neither the floating tags nor GitHub's `releases/latest` do.
2. The policy applies a release only when all of these hold: the operator
   turned automatic patches on; the signed manifest says `security.fix` and
   the running version is inside `auto_apply.from`; `not_before` has passed;
   no `operator_action` entry is newer than the running version; the time is
   inside the operator's maintenance window, if one is set; no signed
   withdrawal exists.
3. **Spread.** Each updater adds a random offset (up to six hours) after
   `not_before`, fixed per site, so sites do not restart together.
4. **Withdrawal.** The signed statement from stage 1. The feed repeats it
   for display, and the feed's word alone withdraws nothing: an unsigned
   flag would let whoever holds kilncms.dev's key stop security patches
   everywhere, on sites nobody is watching. A withdrawal is reported and
   mailed to platform admins.
5. **Telling people.** The updater writes a report (marked automatic), so
   the System page and the mail to platform admins show what happened and
   why, with the advisory linked. An optional notice a set time before
   applying.
6. When a security release exists and the updater will *not* apply it
   (operator action needed, outside the range, automatic patches off, feed
   and registry disagree), the report says why, the System page and the
   Security posture check show it, and platform admins are mailed.
7. The release process gains a rule: a security patch release changes as
   little as possible, so that it can be marked safe to apply automatically.
   `docs/releasing.md`, "Patch releases and backports", says how to decide.
8. `SECURITY.md` and `docs/security-posture.md` describe the mechanism and
   its limits.

Done when: kilncms.dev and a second test site have taken a real patch
release automatically, a withdrawn release has been shown to stop spreading,
and a deliberately broken patch has been handled as the rollback rule says
in the end-to-end job.

**What "right away" means.** For an opted-in site, 6 to 12 hours after
release with the settled defaults. Advisories are published at release, so
for those hours the fix and its diff are public while the site is not yet
patched. That is still far shorter than waiting for an operator. The delay
is a time gate and not a canary: nothing measures whether early sites are
well; it gives a person time to notice and withdraw.

## Stage 4: managed platforms and projects that build their own image

Goal: the same button and the same automatic patches where there is no host
to put a script on.

The updater's flow does not change. It runs as a scheduled job the operator
controls, and the recommended home is a scheduled GitHub Actions workflow in
the operator's own repository, shipped as a template. The platform's deploy
token is a secret of that repository. **The app never holds it.**

| Platform | The swap | Rollback |
|---|---|---|
| Fly (first) | `fly deploy --image <digest>` | Fly's own health-checked deploy; redeploy the old digest where allowed |
| Render | Set `image.url` to the digest through the API | Redeploy the old digest where allowed |
| Railway | Set the service's image through the API | Redeploy the old digest where allowed |
| DigitalOcean | `doctl apps update --spec` with the digest | Redeploy the old digest where allowed |

Each adapter is its own piece of work and its own PR. Fly is first; the rest
follow in the order operators ask for them. Each one needs its API checked
against current documentation when it is built; the table is the intent, not
a verified recipe. The platform templates in `docs/deploy-platforms.md` stay
pinned to an exact tag.

A platform can run several machines and roll them. Each adapter has to
define "the running version" (every machine on the same digest, or the
upgrade does not start) and "the upgrade succeeded" (every machine on the
target digest and healthy).

**Projects that build their own image** (a pinned Kiln checkout plus an
overlay) cannot take an image from upstream. For them a second workflow
template runs `mix kiln.update --check --exit-code` on a schedule and, when
it is behind, runs `mix kiln.update` on a branch and opens a pull request
with the upgrade notes the task already prints. For a security release the
pull request is labelled as such. Whether it is merged automatically is the
project's own decision about its own CI.

A scheduled workflow is slower than a host timer, and often late. For the
button, the System page can show a "run the workflow now" link.

Done when: for each platform shipped, a test app has upgraded with the
button and taken an automatic patch; and the example overlay project has
received and merged an upgrade pull request.

## Risks

| Risk | What limits it |
|---|---|
| A broken release reaches every opted-in site | The delay, the spread, signed withdrawal, the rollback rule, and running it on kilncms.dev first. The delay is time for a person, not an automatic check |
| The release workflow, or the right to push a version tag, is taken over | The tag ruleset, the approval, and the unforgeable claim from stage 1. Not eliminated: see the ADR |
| An upgrade fails after a migration and cannot be rolled back by image | Such a release is never applied automatically; the button says before the press that there is no automatic way back; the backup before migrations exists |
| A release's `rollback_to` or `operator_action` is written wrongly | Both default to the careful answer; the release checklist has a second look; the end-to-end job exercises the declared rollback |
| The registry hides a release or a withdrawal | The updater compares the registry with the feed and reports a disagreement; it cannot be made to install anything |
| The updater has a bug | The policy is ordinary tested Kiln code; the script is small; both only ever deploy signed releases |
| Sigstore or GHCR is unreachable | The updater does nothing and reports it. An outage never weakens verification |
| A large database makes the boot outlast the health budget | The pre-flight estimates from the last backup's duration and raises the wait; documented with the existing advice to back up just before |
| A manual `docker compose up -d` after an upgrade | The digest is in `.env.prod`, the file the manual command already reads |
| The updater's polling contradicts "no request unless an admin opens the page" | The updater is installed on purpose; the docs for `KILN_UPDATE_CHECK` and `Kiln.Updates` are corrected to say who asks and when |

## Decisions made

The owner settled these on 2026-12-24.

1. **The Compose updater ships as a host script first, and as a container
   afterwards.** The host script is the default and the one the guide leads
   with. The container variant comes later in stage 2 for operators who
   prefer it, under the conditions the ADR sets for it.
2. **Automatic patches wait 6 hours and spread over up to 6 more.**
3. **A patch release never carries a contract-phase migration.** It becomes
   a rule in `docs/releasing.md`, checked when the release is cut.
4. **Publishing a release image needs the owner's approval**, through a
   `release` environment on the publishing job. Agents currently share the
   owner's token, so the approval is worth most once they have their own
   identity; it is turned on now regardless. The critic's review added that
   the approval needs a tag ruleset beside it to mean anything (stage 1).
5. **Fly is the first managed platform in stage 4.**
6. **The button offers patches and minors from its first version**, with the
   upgrade notes shown before a minor, one minor at a time.

Changed after a critic's review of the first draft, and not yet confirmed by
the owner: the policy runs as Elixir from the running image and not in the
script; rollback and operator-action fields are written by a person;
withdrawal is signed; the updater identifies the running version from the
image and refuses images that are not published releases.

## Progress

- **Stage 1, steps 1, 3 and 4 (2026-12-24).** The claim exists: Sigstore's
  certificate has a "Deployment Environment" extension
  (`1.3.6.1.4.1.57264.1.23`) holding the job's environment name, beside the
  workflow path, the source ref and the commit. An environment's protection
  rules live in the repository's settings, so a tag pusher cannot grant
  themselves the claim by editing the workflow. The updater therefore
  requires three things of a certificate: the release workflow's path, a
  final version tag as the source ref, and the environment `release`.
  `release.yml` now runs in that environment and attests build provenance
  to the pushed digest, and `docs/deploy.md` has the verification command.
  `gh attestation verify` has no flag for the environment, so the updater
  reads the extension itself.
- **Stage 1, step 2, and the environment's rules (2026-12-24).** Both are
  repository settings, so nothing in the tree shows them. The `release`
  environment has the owner as required reviewer and deploys only from
  `v*.*.*` tags. A tag ruleset, "Version tags: admins only", lets only
  repository admins create, move or delete `refs/tags/v*`. Two limits:
  admins can bypass the environment's reviewer (as on the `npm` and `hex`
  environments), and agents still share the owner's admin token, so neither
  setting separates an agent from the owner yet.
- **Stage 1, the manifest, the patch rule, withdrawal and the feed's marker
  (2026-12-24).** `Kiln.Release.Manifest` and `mix kiln.release.manifest`
  build the manifest from the release's CHANGELOG section and the
  declarations in `rel/release_manifest.exs`. `release.yml` builds it in a
  job with no permission to publish, before the approval, and the image job
  signs it for the pushed digest under the predicate type
  `https://kilncms.dev/attestations/release-manifest/v1`, with its clock
  moved to the moment of publishing. `mix kiln.migrations.check
  --patch-release` runs in the same first job. `withdraw-release.yml` signs
  a withdrawal behind the same approval; it is run from the release's own
  tag, which is the only ref the environment accepts and which puts the
  version in the certificate. The release feed gains an optional
  `security_fix` field and the System page shows it as a label. Three
  things the updater must do follow from how this was built:
  - require that a withdrawal's `version` equals the version in the source
    ref of the certificate that signed it;
  - refuse a digest that carries more than one manifest;
  - never read the feed's `security_fix`: it is unsigned.

  Not done: the `release` type on kilncms.dev has no `security_fix` field
  until someone adds it in `/editor/types`. Until then the script says so
  and publishes as before, and no site shows the label.
- **Stage 2, the design of the request, the report and the credential
  (2026-12-24).** A critic pass on the in-app piece changed seven things,
  all now in "The upgrade request" and "The updater's credential" above: the
  resources live in the existing `KilnCMS.Security` domain (a new domain
  breaks every overlay project's domain list); the credential is its own
  kind; expiry is a stored time and no read writes; a claim is idempotent; a
  terminal report closes its request; the routes have their own pipeline;
  outcomes and reasons tolerate values from a newer updater. It ships as two
  pull requests: the request and the report first, then the credential and
  the endpoints. The heartbeat and "what is available" status the System
  page needs is a separate single-row resource, built with that page.
- **Stage 2, in the app, items 1 and 3 (2026-12-25).** The request and the
  report merged first; the credential, its plug and the three endpoints
  follow. What the credential keeps from the API keys: a hash and no token,
  binding to networks, revocation by a restore, purging from a staging
  copy. A restore also ends every open request. The routes are outside the
  console's admin allowlist, because the updater calls the site's public
  address, and are labelled Experimental until an updater ships. **Not
  built yet: any way to create a credential from the console.** It comes
  with the System page, so until then the endpoints cannot be used on a
  real site. Left in stage 2: the policy command, the System page with the
  button and the credential's controls, mail, the script, and the
  end-to-end job.
- **Stage 2, in the app, item 2: the policy command (2026-12-28).**
  `Kiln.Release.UpgradePolicy` and `bin/upgrade-policy decide|reach`. A
  critic pass and three owner decisions changed the design above:
  - It cannot run through `kiln_cms eval`, which reads the runtime
    configuration and fails without the site's secrets. The script starts
    the release's own `erl` with an empty environment. The VM prints to
    standard output on its own, so the answer leaves on a separate file
    descriptor that the script maps back to standard output.
  - The certificate's claims are checked here and not in the shell: the
    updater passes each statement with its certificate, and the command
    requires the repository, the workflow, a version tag, the `release`
    environment, GitHub's issuer and a GitHub-hosted runner.
  - Three answers: apply, refuse, wait. Exit 0 only for apply.
  - A manifest may carry `requires.policy`. `schema` never bumps.
  - A withdrawal stops automatic application only, as the release guide
    already said; a button may still apply it, with a warning.
  - Owner decisions: the automatic-patch rules ship now; pressing the
    button is the acknowledgement of operator actions; a site on a release
    candidate may go to that version's final release, by the button only.
  - `reach` works out which versions are in reach. The System page and
    stage 3 call it.

  Frozen from the first release that ships it: the invocation, the exit
  codes, how an unknown input version, an unknown withdrawal scope and an
  unparseable version requirement are treated, and the certificate
  conditions. Not verified: a certificate from the real `release`
  environment (no release has one yet) and the published amd64 image. Left
  in stage 2: the System page with the button and the credential's
  controls, mail, the script, and the end-to-end job.

## Still open

- Each managed platform's digest-deploy call.

## Issues to file

One per row, each small enough for one PR unless marked. Stage 1 extends
#3909 and files nothing new for signing itself.

| Stage | Issue |
|---|---|
| 1 | Trust root: the unforgeable claim, the tag ruleset, the `release` environment |
| 1 | Release manifest: format, builder task, attestation in `release.yml` |
| 1 | Release-time check: no contract migration in a patch release |
| 1 | Signed withdrawal workflow |
| 1 | Release feed and System page: show "security fix" (display only) |
| 1 | Docs: verifying an image; release checklist |
| 2 | Request and report resources, the updater's credential, the two endpoints |
| 2 | The policy command and its tests |
| 2 | `kiln-updater.sh` for Compose, with its registry-backed tests (large) |
| 2 | The updater as a container, after the script |
| 2 | System page: the button, progress, outcome; mail |
| 2 | End-to-end upgrade job; the guide |
| 3 | Timer mode, spread, maintenance window |
| 3 | Reading withdrawals; reporting and mailing a patch that was not applied |
| 3 | Posture check for "a security release is waiting" |
| 3 | Release process and SECURITY.md |
| 4 | Fly adapter and its workflow template; then one per further platform |
| 4 | Upgrade pull-request workflow template for overlay projects |
