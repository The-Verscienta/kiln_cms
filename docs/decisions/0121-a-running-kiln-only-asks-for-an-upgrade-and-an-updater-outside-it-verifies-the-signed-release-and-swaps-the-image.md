# 0121. A running Kiln only asks for an upgrade, and an updater outside it verifies the signed release and swaps the image

- **Status**: proposed (2026-12-24). Nothing here is built. The record is
  written first because the choice shapes four stages of work and is hard to
  change once operators have installed an updater.
- **References**: the plan,
  [`docs/plans/2026-12-24-one-button-upgrade.md`](https://github.com/The-Verscienta/kiln_cms/blob/main/docs/plans/2026-12-24-one-button-upgrade.md);
  [#3909](https://github.com/The-Verscienta/kiln_cms/issues/3909) (signature,
  provenance and SBOM for the release image, which stage 1 depends on);
  [#1877](https://github.com/The-Verscienta/kiln_cms/issues/1877) and
  [#1870](https://github.com/The-Verscienta/kiln_cms/issues/1870) (the release
  feed); [#2522](https://github.com/The-Verscienta/kiln_cms/issues/2522) (the
  core's security notices); [#2228](https://github.com/The-Verscienta/kiln_cms/issues/2228)
  (the backup before migrations);
  [ADR 0117](0117-a-security-notice-matches-on-its-affected-range-alone-and-patched-versions-are-only-displayed.md)
  (how a notice is matched to a running version).
- **Changelog**: none yet.

## The problem

Upgrading a Kiln deployment is a manual edit. `Kiln.Updates` tells a platform
admin on the System page that a newer release exists, and
`Kiln.SecurityNotices` tells them when the running version is covered by a
security notice. Then the admin changes an image tag by hand and redeploys
([Upgrading a deployment](../deploy.md#upgrading-a-deployment)). A security
fix therefore reaches a site only when its operator reads the notice and has
time to act.

Two things are wanted: a button that upgrades to the next release, and
security patches that arrive without anyone pressing it.

Both need something to replace the running image, and a running Kiln cannot
do that to itself. `Kiln.Updates` says so in its own moduledoc: a deployed
instance runs from an immutable image and "cannot update itself". So the
question this record answers is **what gets the power to change what a site
runs, and what that thing trusts**.

That power is the most dangerous one in the system. Whoever holds it can run
any code with the site's database credentials and signing secrets. The design
is judged by what an attacker gains from each thing they might take over: an
admin account, the app itself, kilncms.dev, the image registry, or the
release workflow.

## The decision

**1. The app asks; it never acts.** The app records an *upgrade request*
naming a version, and displays what the updater reports. It holds no
container socket, no platform deploy token and no registry credential. A
request is a wish. It carries no image reference, no digest and no URL, only
a version number.

**2. An updater outside the app does the work.** It is a small program the
operator installs next to the deployment: on the host for the reference
Compose stack, or as a scheduled job for a managed platform. It polls the app
over HTTP with a credential that can do three things only: read the open
request, claim it, and report what the updater did. The app never connects to the
updater, so the updater listens on nothing.

**3. Nothing the app says is an input to a safety decision.** The app can be
compromised, so the updater takes from it only the wished-for version.

- The running version comes from the running image's own digest and its
  signed manifest, never from the app. An app that could claim to be older
  than it is could obtain a "forward" move to a release with a known flaw.
- What the updater reports back is for display. Nothing reads it to decide
  anything, so a forged report changes a page and no more.
- Automatic patches do not go through the request at all. An open request,
  or an app that answers nothing, cannot hold a security patch back.

**4. The updater trusts a signature, and nothing else.** Before it changes
anything it resolves the wished-for version to an image digest and verifies,
with Sigstore, that the digest was signed by the configured repository's
release workflow on a final version tag. A *release manifest* is attached to
the digest as a signed attestation and says what the updater needs to decide.
There is exactly one manifest per digest, issued at release and never
re-issued; the updater refuses a digest that carries two. The feed on
kilncms.dev, the registry's tag list and the app's request are used to
*discover* a version. None of them is believed about what a version contains.

**5. The updater has its own rules, which a request cannot relax.**

- It never moves to a lower version, and never to a pre-release.
- It moves within the running minor line, or to the next minor, and no
  further in one step. It never crosses a major version.
- It upgrades only a site whose running image is itself a signed upstream
  release. A locally built image, an overlay project's image or an ML build
  is refused: the published image is the lean core, and swapping it in would
  remove code that site depends on.
- It deploys by digest, never by tag, and never lets a missing image fall
  through to a local build.
- It applies a release automatically only when the signed manifest marks it
  as a security fix that is safe to apply to the running version, the
  operator opted in on the updater, and the release has passed the delay the
  manifest sets.
- It rolls back on its own only when the new image failed before any
  migration ran, or when the manifest lists the old version as safe to return
  to. Otherwise it stops and reports.

**6. Rollback safety is declared by a person, per release.** The
expand/contract migration rule is necessary for an image rollback and not
sufficient. `docs/releasing.md` records hazards that no migration shows: a
new value in an atom column, job arguments a previous release cannot run, a
security control that a rollback silently drops (an API key bound to a
network works from anywhere on the release before the binding existed). So
the manifest's rollback range is written by the release's author from that
release's "Rolling back past" notes, and it defaults to empty.

**7. Automatic security patches are opt-in, patch-level only, and spread
out.** Each updater picks a random offset inside a window, so sites do not
all restart in the same minute. A release can be withdrawn from automatic
application while it is still spreading, by a signed statement and not by an
edit to the feed.

**8. The policy runs as Kiln code; the script only fetches and swaps.** The
decision (version ranges, the manifest, the rules above) is an Elixir command
in the image, run from the *currently running, already verified* image with
no network, and tested in ExUnit. The shell around it pulls, runs `cosign`,
and swaps. Policy written in portable shell would be the riskiest code in the
feature.

**9. One updater, several ways to swap.** The Compose stack, each managed
platform and the pull-request bot for projects that build their own image
share discovery, verification and policy. Only the last step differs.

### What an attacker gets

| Taken over | Without this design | With it |
|---|---|---|
| A platform admin account | n/a (no button today) | Can ask for an upgrade to a genuine, signed, newer release, at most one minor ahead. Can mint an updater credential and forge status that only a page displays |
| The app (remote code execution) | n/a | The same. It cannot name an image, lie about the running version, or delay an automatic patch, and it has no credential that deploys anything |
| kilncms.dev or its admin key | Can show false release news | Can announce genuine releases early. Cannot hide one from the updater, which also lists the registry's tags, and cannot withdraw one |
| The registry account, or a tag moved by hand | Every site on a floating tag runs the attacker's image on its next pull | Cannot install anything unsigned. Can hide releases and withdrawals from the updater until someone notices the registry and the feed disagree, which the updater reports |
| The updater's credential | n/a | Can read the open wish, and forge displayed status. Can also claim each button press and close it with a forged report, so the button does nothing until the credential is revoked. Cannot install anything, and cannot hold back an automatic patch |
| The release workflow, or the right to push a version tag | Everything | Everything. This is the trust root |

The last row does not improve, and the record should not pretend it does. An
auto-updater makes a compromised trust root reach sites faster than a manual
process would.

An approval on the publishing job is not enough to protect it. The workflow
that runs for a tag is whatever that tagged commit contains, so anyone who
can push a `v*` tag can tag a commit whose workflow has no approval step and
still obtain a certificate naming the release workflow. Stage 1 therefore
needs a tag ruleset that restricts who can create version tags, and the
updater should verify a claim the tag pusher cannot forge (that the release
ran in the protected environment, or that its commit is on `main` or a
release branch). Which signed claim can carry that is not yet established and
is stage 1's first task.

The delay before automatic application is a time gate, not a health check:
nothing measures whether early sites are well. It buys hours for a person to
notice and withdraw. It also means an opted-in site is exposed for the length
of the delay and spread after an advisory is public. Both are accepted.

## What was rejected

**The app holds a deploy credential and calls the platform or the Docker
socket itself.** This is the shortest path to a working button. It also turns
any code-execution bug in a CMS that parses uploads, renders user content and
loads plugins into permanent control of the host. The app's own compromise
must not be able to choose what runs next.

**A generic image updater (Watchtower and the like) on a floating tag.** It
exists and needs no work. It follows a tag, so it trusts the registry account
and whoever can move a tag. It cannot tell a security patch from a minor
release with migrations, cannot stay on the previous minor's patch line
(floating tags never move backwards, see
[Which tag to pin](../deploy-platforms.md#which-tag-to-pin)), knows nothing
about the backup before migrations, and does not roll back. Operators who
want it can keep using it; Kiln should not recommend it for unattended
security updates.

**The updater as a container on the app's network.** A container with the
Docker socket mounted is easier to install than a host script, and equal to
it in privilege. Put in the same Compose project as the app, it would sit on
a network where a compromised app can reach it. So the host script comes
first and is the default: it has no network presence at all, and the
repository already ships host-run scripts on a timer (`scripts/backup.sh`),
so operators know the pattern. A container variant is allowed, on three
conditions: it joins no network the app is on, it publishes no port, and it
runs the same script with the same rules.

**Hot code upgrades (OTP relups).** They avoid the restart. Relups need every
release to ship correct upgrade instructions for every process's state, they
cannot change native dependencies (libvips, bcrypt, the Postgres client), and
a wrong one fails on a live node with no clean way back. Not worth it for a
restart that takes seconds.

**Push: kilncms.dev tells sites to upgrade.** "Right away" would be literal.
It needs kilncms.dev to know every site and reach it, which breaks the
promise in `Kiln.Updates` that a check discloses nothing about the
installation, and it makes kilncms.dev a single place from which every site
can be commanded. Polling with a random offset gives up hours, not safety.

**Trusting the feed's word about a release.** The feed is content on a Kiln
site, written with an API key. Any claim that decides whether code is
installed unattended, including the claim that a release was withdrawn, has
to be signed by the release workflow. An unsigned withdrawal would let
whoever holds that key stop security patches everywhere, quietly, on sites
nobody is watching. The feed repeats signed facts for display, kept visibly
apart from them.

**Deriving the rollback range and "operator action" from the repository.**
Tempting, because it removes a release step. The rollback range cannot be
derived (decision 6). "Has an Upgrade notes section" cannot stand for
"operator must act", because every recent release has one, patches included,
so automatic patches would never fire. Both are explicit per-release fields.

**Applying security patches to everyone by default.** A site whose operator
never opted in would restart on a schedule they did not choose, on a release
they did not read. The System page will say clearly that automatic patches
are available and off; turning them on is one setting on the updater.

## Consequences

- Every deployment that wants the button has one more thing installed and
  kept current. After a successful upgrade the updater refreshes itself, and
  the host's copies of `backup.sh` and `restore.sh`, from the verified image
  (never from a running container). With automatic patches on, that is
  unattended root code on the host from the same trust root as the app. An
  operator can turn the refresh off.
- The reference Compose stack builds its image locally by default. A site
  must first move to the published image to be upgradable this way, and
  overlay or ML sites cannot: they get the pull-request bot.
- The network-behaviour promise changes for sites that install the updater:
  it polls on a timer, where today a request is made only when an admin opens
  a page. The requests stay as anonymous as they are now, and they come from
  the updater, not the app. `KILN_UPDATE_CHECK=false` still means the app
  itself asks nothing; such a site learns of a release from what the updater
  reports.
- A release gains a manifest with fields a person writes. The rollback range
  defaults to empty and "operator action" defaults to required for a minor,
  so a forgotten field makes the updater more careful and never less.
- Forks sign with their own workflow. The updater's trusted identity is a
  setting that follows `KILN_UPDATE_REPO`, with no fallback to upstream.
- Kubernetes and other orchestrated deployments are not served by the
  updater. They get the signature and the manifest, which their own tooling
  can verify, and documentation for doing so.
