# 0116. A security notice matches on its affected range alone, and patched versions are only displayed

- **Status**: accepted (2026-12-17). Records the rule #2522 introduced for
  the core and #1873 for plugins, now also applied to the plugin SDK (#2626).
- **References**: [#2626](https://github.com/The-Verscienta/kiln_cms/issues/2626)
  (notices that name `kiln_plugin`); [#2522](https://github.com/The-Verscienta/kiln_cms/issues/2522)
  (`core.security_notices`); [#2566](https://github.com/The-Verscienta/kiln_cms/issues/2566)
  (per-package `affected_ranges`); [#1873](https://github.com/The-Verscienta/kiln_cms/issues/1873)
  (kilncms.dev notices on plugins).
- **Changelog**: the release that ships #2626.

## The problem

A security notice on kilncms.dev carries two version texts, both written by
`scripts/publish/security.exs` from the GitHub advisory:

- `affected_versions`, the vulnerable range (with `affected`, the same ranges
  per package, since #2566);
- `patched_versions`, the releases that carry the fix.

Kiln has three readers that decide whether a notice covers a running version:
`Kiln.SecurityNotices.Core` for the core, `Kiln.SecurityNotices.Sdk` for the
plugin SDK it bundles, and `Kiln.Plugins.Health.Evaluate` for installed
plugins. Each needs one rule for which text decides. Every future advisory is
read through that rule, so it is worth stating once.

Reading `patched_versions` as a verdict ("the running version is at or above
a patched release, so it is safe") goes wrong in two ways the publisher
produces in practice:

- **An unfixed line.** The publisher lists only lines that have a fix. An
  advisory affecting `>= 1.2.0, < 1.2.4` and `>= 1.3.0` lists `1.2.4` as
  patched. A version `1.3.1` is above `1.2.4` and would read as fixed.
- **A regression.** A range that reopened after a fix (`>= 1.5.0`, patched
  `1.3.2`) puts a vulnerable `1.5.2` above the listed fix.

Both turn a known hole into a pass, which is the one answer a security check
must not give wrongly.

## The decision

The affected range alone decides whether a notice covers a version.
`patched_versions` is shown to the reader ("fixed in 1.8.1") and is never
consulted.

- A version inside an affected range that parses is a match, at any
  severity for the core and the SDK (`core.security_notices` fails).
- A version outside every one of the notice's ranges, every one of them
  readable, is not covered. One unreadable range makes the notice
  unplaceable instead, unless a readable range covers the version.
- A range that can't be read (empty, malformed, the literal `unknown`), or a
  notice whose joined range covers the version but names several packages
  with no record of whose range matched, is **unplaceable**: listed, never a
  match, never a pass (the check is unknown).
- Where the notice carries per-package `affected_ranges`, only the reader's
  own package's ranges are read (the SDK reader and the plugin reader do
  this; the core reader still reads the joined text).

GitHub's vulnerable range already excludes the fixed releases, so in the
common case the two texts agree and nothing is lost. Where they disagree,
the range errs on the strict side: a loose range that was never narrowed
flags a fixed version as covered. That is a false alarm an operator can
check against the advisory, which is better than a silent pass.

## What was rejected

- **Patched decides when present.** Fails on both cases above.
- **Affected or patched, whichever says "safe".** The same failure, reached
  by a different route.
- **Both must agree, otherwise unknown.** Every advisory with an unfixed
  line or a regression would read as unknown forever, and the common case
  gains nothing over reading the range alone.

## Consequences

- A publisher who wants a notice to stop flagging a release narrows its
  affected range; editing `patched_versions` changes only the text shown.
- Builds from `main` between releases report the last release's version, so
  they can read as covered after the fix merged
  ([security posture guide](../security-posture.md#security-notices-for-kiln)).
