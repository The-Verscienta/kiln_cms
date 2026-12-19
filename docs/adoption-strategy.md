# Independent adoption

**Status: proposed pilot · Reviewed 2026-12-18.** The [roadmap](../ROADMAP.md)
asks whether a team can adopt Kiln without the maintainer operating its site.
The [editor beta](beta-testing.md) measured individual tasks. This pilot
follows an organization through migration, publishing and an upgrade.

## Recruit and observe

Invite three unrelated organizations for six weeks each. Start with a
professional association, a technical publisher and a health information
publisher. Agree on a content collection, an operator, a correction scenario
and permission to report anonymized results. Record every intervention by
the Kiln team. Use synthetic content for public exercises.

| Stage | Observation | Decision |
|---|---|---|
| Install | Time from first attempt to a working site, blocked steps and help hours | Fix the most frequent blocker before expanding recruitment. |
| Migrate | Compare source IDs, rendered headings, media, metadata, routes, redirects and internal links after an [import](content-portability.md). | Agree on thresholds before import. Review all missing records and unexpected changes before cutover. |
| Publish | Time to first approved publication and first downstream update | Identify where an editor or developer needed assistance. |
| Correct | Change a fictional safety notice, withdraw it and inspect two consumers, one deliberately stale. | Can a new evaluator identify the stale copy and explain the history in under ten minutes? |
| Operate | Independent days in operation, first upgrade, downtime and unresolved requests | Identify what the operator still needs from the maintainer. |

Start with a single import. If teams need ongoing comparison, trial a
read-only WordPress source and a disposable preview with external publishing
and notifications disabled. Check repeated imports, changes and deletions
before trusting the comparison. A pilot must leave the source intact.

## Score the cohort

Aim for three participants, two real publishing workflows and one independent
installation operating for at least 30 days. Continue follow-up at day 90
and the first upgrade. A team that stops is valuable evidence.

Use voluntary surveys, pilot reports and consent-based demo measurements.
Self-hosters need no reporting connection. Count each organization once.
For each step publish completions over entrants, withdrawals, non-responses
and median time among completers. For retention, count organizations still
operating over installations old enough for the checkpoint. Show unknowns
separately and suppress details that could identify a small participant.

Each quarter publish results, limitations and the most common abandonment
reasons, up to five. Keep the [walkthrough estimates](https://github.com/The-Verscienta/kiln_cms/blob/main/docs/plans/usability-test.md)
separate from observed participants. Use the findings to reprioritize
the [adoption issues](../ROADMAP.md).
