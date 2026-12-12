# 0107. A posture check reads the enforcing resolver, and a plugin check runs with no actor, under a deadline, with its result sanitized

- **Status** — accepted (2026-12-11), recording the choices that shipped with
  the Security posture page (#2252) in 1.9.0, and the deadline on a plugin's
  metadata added by #2523.
- **References** — [#2252](https://github.com/The-Verscienta/kiln_cms/issues/2252)
  and [#2520](https://github.com/The-Verscienta/kiln_cms/pull/2520), the page;
  [#2523](https://github.com/The-Verscienta/kiln_cms/issues/2523), which asked
  for this record. `KilnCMS.Security.Posture`,
  `KilnCMS.Security.Posture.Registry`, `KilnCMS.Security.Posture.Runner`,
  `Kiln.Security.Check`, `Kiln.Security.Check.Context` and
  `Kiln.Security.Check.Result.sanitize/1`. The guide is
  [Security posture](../security-posture.md), in particular
  [Unknown and "could not run" are not OK](../security-posture.md#unknown-and-could-not-run-are-not-ok)
  and [How the checks are run](../security-posture.md#how-the-checks-are-run).
  [ADR 0108](0108-the-posture-json-is-a-cached-open-contract-behind-the-allowlist-and-never-answers-a-draft-write-key.md)
  records the JSON endpoint's own choices.
- **Changelog** — [1.9.0, Added](../changelog/v1.9.0.md#security-posture).

## The problem

The Security posture page says, line by line, whether a setting that matters
for security is on. It is only worth having if a green line can be trusted,
and two easy implementations make green lines that lie:

1. **Reading the settings row.** Most of Kiln's security settings are a row
   (the site's session policy, its admin allowlist, its password policy) read
   by a resolver that the enforcing code calls. Several of those resolvers
   fail open on purpose: `KilnCMS.Accounts.IdleTimeout` answers "no timeout"
   when it cannot read the policy, so a database blip does not sign everyone
   out; the breached-password policy answers "warn". A check that read the
   row itself could say "on" for a value enforcement never applies (a
   malformed row, a conversion the resolver rejects), and a check that called
   the fail-open resolver would turn "could not read" into "off", or worse
   into "on".
2. **Treating a broken check as no news.** A check that raises, times out or
   answers nonsense has to land somewhere in the summary. Dropping it, or
   counting it as a pass, turns a broken check into a green page.

The page also runs code Kiln did not write: a plugin adds lines through
`c:Kiln.Plugin.security_checks/0`. That code runs on every page view of an
administrator, so it needs a trust model.

## The decision

### A core check reads what enforcement reads, and "could not read" is never a pass

- A core check answers from the same function the gate it reports on reads
  (`IdleTimeout`, `AdminAllowlist`, `PasswordPolicy`, `KilnCMS.Challenge`,
  the endpoint's compiled configuration), never from the settings row alone.
- Where that resolver fails open, the check calls an existence-aware twin of
  it that can say "I could not read it" (`IdleTimeout.read_policy/1`, say),
  and answers `:unknown`.
- `:unknown` and `:error` (crashed, timed out, invalid result, no room to run)
  both count as a warning in `KilnCMS.Security.Posture.overall/1`. Only
  `:pass` and `:n_a` lines can leave the page green.

### A plugin check runs with no actor, under a deadline, and its result is sanitized

- **No actor.** `Kiln.Security.Check.Context` carries the site, the build
  environment, the report's `now` and the reader's locale. It does not carry
  the person reading the page. A check is not run as anyone, so it cannot act
  with an administrator's rights, and what it reveals is exactly its summary,
  details and facts. The core's own checks read with `authorize?: false` and
  report counts and names, which is why every `:deployment` line is shown to
  platform administrators only.
- **A deadline per check.** `KilnCMS.Security.Posture.Runner` runs every
  check at once, each in its own task under
  `KilnCMS.Security.Posture.TaskSupervisor` (at most 50 at once), each with
  its own deadline (the check's `timeout/0`, held to 100..5000 ms). The task
  arms `:timer.kill_after/1` before it calls the check, so it dies on time
  even if the page that started it has gone, and cancels the timer once the
  check returns. Work the check hands to another process is not covered.
- **A deadline on the metadata too (#2523).** `id/0`, `title/0`, `scope/0`,
  `description/0` and `timeout/0` are read on every report.
  `KilnCMS.Security.Posture.Registry.checks/1` reads the core's in the caller
  and every plugin's in a task of its own (one per plugin, 1000 ms, the
  reader's locale set for every Gettext backend). A plugin whose metadata
  blocks is killed and logged, instead of hanging the page and holding one
  of the site's three report slots. Its checks are replaced by one `:error`
  line, `core.plugin_checks_unread`, under **This site**, naming the plugin;
  so is a plugin whose metadata could not be read because the reading
  crashed or the task supervisor was full. A missing plugin check therefore
  never leaves the report green.
- **A sanitized result.** `Kiln.Security.Check.Result.sanitize/1` trims the
  summary and details, keeps a fix link only when it is a console path and a
  docs link only when it is `https://`, keeps only scalar facts, and repairs
  invalid UTF-8. A result that is not a `Result`, or one the sanitizer cannot
  read, is an `:error` line. An exception is logged on the server and never
  shown.

## What was rejected

- **Running a check as the reader.** It would let a check use the reader's
  rights (an administrator's) and make the same check answer differently per
  reader, which a cached monitoring snapshot cannot represent.
- **Running checks in the page's process, one after another.** One slow or
  blocking plugin would hang the page, and the page would wait for the sum of
  every deadline rather than the longest.
- **Letting a check fall back to the settings row when the resolver fails.**
  That is the green line that lies.
- **Showing one `:error` line per check whose metadata timed out.**
  Without its `id/0` and `scope/0` there is no id to show it under, nor a
  section to show it in, so the one stand-in line takes a core id and the
  site's section (a site's administrators see a plugin's site checks, and
  which scope the unread ones have is not known).
- **Leaving an unreadable plugin's checks out, as a module that does not
  conform to `Kiln.Security.Check` is.** A blocked or crowded-out read is
  not the plugin author's static mistake that `mix kiln.plugins.doctor`
  catches before deploy; it happens at runtime, and leaving it out would let
  a busy server turn a failing plugin check into a green report that the
  monitoring snapshot then caches for 30 seconds. (A non-conforming module
  is still left out and logged; the doctor reports it.)
