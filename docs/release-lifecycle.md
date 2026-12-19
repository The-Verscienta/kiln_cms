# Release lifecycle and the next major

**Status: current policy and proposed readiness checks · Reviewed 2026-12-18.**
Use the [release runbook](releasing.md) for commands and the
[security policy](https://github.com/The-Verscienta/kiln_cms/blob/main/.github/SECURITY.md)
for supported versions. This plan does not extend support.

## Choosing a release

Patch releases fix defects. Minor releases add compatible capabilities and
may include migrations. Reserve a major for a change that breaks a covered
contract. Check the [overlay contract](overlay-contract.md) and the
[HTTP compatibility rules](api.md) before assigning a version.

Today the newest minor receives fixes. The preceding minor of the same
major receives security fixes only for 90 days from its replacement,
subject to the policy's previous-minor limit. The window does not carry
across majors. Review the transition explicitly before a major upgrade.

## What belongs in 2.0?

Review the [milestone](https://github.com/The-Verscienta/kiln_cms/milestone/17)
against the contract. The December review identified four candidates.

| Candidate | Release decision to make |
|---|---|
| [Taxonomy consolidation](https://github.com/The-Verscienta/kiln_cms/issues/1595) | Removing covered Category and Tag resources requires a major. Confirm the replacement, migration and deprecation sequence before accepting it. |
| [Deployment templates](https://github.com/The-Verscienta/kiln_cms/issues/1529) | Rehearse fresh setup, publication, restart and persistence on each supported platform. Ship compatible templates earlier if ready. |
| [Answer source IDs and slugs](https://github.com/The-Verscienta/kiln_cms/issues/1862) | Deferred while frozen. If reconsidered, first check whether the response can grow additively. |
| [Plugin editor notices](https://github.com/The-Verscienta/kiln_cms/issues/1863) | Deferred while frozen. If reconsidered, check existing plugin implementations before changing callbacks. |

Milestone membership alone does not authorize breaking changes. Record the
decision on each issue before scheduling the release.

## Proposed 2.0 review checklist

A release owner should link evidence on the milestone for each item or
record why it does not apply. Keep the existing release and security checks.

- [ ] Inventory removals, deprecated surfaces and HTTP changes. Verify the
  replacement worked alongside the old surface for at least one minor and
  supply before/after upgrade notes before using `--allow-major`.
- [ ] If taxonomy changes, test the migration on populated data, including
  references and localized routes. Rehearse expand/contract and recovery.
- [ ] Run the supported overlay upgrades and production deployment steps
  with a second operator. Record downtime, migrations, manual steps and
  recovery results. Document any exceptions.
- [ ] Resolve critical defects, run the release checks and publish support
  dates and known limitations for the transition.
- [ ] Record a staging correction and withdrawal. Link the governance trail,
  the measurement window, endpoint counts and any lost or unresolved
  deliveries. Investigate every lost withdrawal before claiming zero loss.

Review [adoption targets](adoption-strategy.md) alongside these results.
Customer counts, paid engagements and pilot participation are independent
of release safety.

## Test continuity before extending support

Under [#3950](https://github.com/The-Verscienta/kiln_cms/issues/3950), a second
developer should build an isolated candidate, fix a defect and upgrade an
overlay using the runbook without production credentials. Record assistance
and fill gaps. Repeat on a scheduled date.

Under [#3949](https://github.com/The-Verscienta/kiln_cms/issues/3949), cost one
12-month LTS line by exercising a backport and upgrade. Name an owner and
confirm capacity before publishing any support calendar. Until a policy change
ships, there is no LTS commitment. Use the [upgrade scorecard](https://github.com/The-Verscienta/kiln_cms/issues/3960)
to compare operator effort over six months on a consistent dataset.
