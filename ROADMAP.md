# KilnCMS roadmap

**Status: active · Reviewed 2026-12-18 against v1.17.0.** This is the order in
which we want to learn and build. [Milestones](https://github.com/The-Verscienta/kiln_cms/milestones)
hold release scope, issues hold acceptance criteria, and the [changelog](CHANGELOG.md)
records what shipped. See the [strategy](docs/path-forward.md) for trade-offs
and the [planning index](docs/planning-index.md) for earlier plans.

**Can another team correct a published mistake, check where the correction
landed and keep operating Kiln without its author?** That question guides
the next cycle. A withdrawal that never arrives or an edit that silently
loses data takes precedence over a new capability.

## Now, next and later

| Workstream | Now | Next | Evidence to collect |
|---|---|---|---|
| Governed publishing | Reproduce a stale receiver and measure [downstream verification](https://github.com/The-Verscienta/kiln_cms/issues/3951) | [Consumer conformance tests](https://github.com/The-Verscienta/kiln_cms/issues/3956) and a [timed correction exercise](https://github.com/The-Verscienta/kiln_cms/issues/3958) | Time to verified correction, stale and unreachable targets, behavior after reconnect |
| Independent adoption | Recruit [three design partners](https://github.com/The-Verscienta/kiln_cms/issues/3948) and establish [activation and retention measures](https://github.com/The-Verscienta/kiln_cms/issues/3962) | Compare [migration fidelity](https://github.com/The-Verscienta/kiln_cms/issues/3953) before adding [one-way preview sync](https://github.com/The-Verscienta/kiln_cms/issues/3955) | Independent installs, successful migrations and reasons teams stop |
| Operations | [Rehearse a release with a second maintainer](https://github.com/The-Verscienta/kiln_cms/issues/3950) and test the cost of [one LTS line](https://github.com/The-Verscienta/kiln_cms/issues/3949) | Once the rehearsal is repeatable, publish [upgrade costs](https://github.com/The-Verscienta/kiln_cms/issues/3960) and run an [independent exit drill](https://github.com/The-Verscienta/kiln_cms/issues/3961) | Operator hours, downtime, manual steps and data preserved on exit |
| Sustainability | [Test demand for paid services](https://github.com/The-Verscienta/kiln_cms/issues/3952) | Share an [ownership cost model](https://github.com/The-Verscienta/kiln_cms/issues/3954) and [procurement evidence](https://github.com/The-Verscienta/kiln_cms/issues/3957), then train [independent agencies](https://github.com/The-Verscienta/kiln_cms/issues/3959) | Delivery cost, willingness to pay and a customer deployment by another team |

### First 90 days

1. **Days 1–30.** Agree on [pilot baselines](docs/adoption-strategy.md),
   interview prospective users and reproduce a receiver that accepts a
   withdrawal while continuing to serve the old page.
2. **Days 31–60.** Compare the first imports, measure a downstream read
   after a change and have a second operator rehearse a release and upgrade.
3. **Days 61–90.** Review retained installations, corrections, support hours
   and abandoned trials. Decide which integrations to extend and whether the
   [support proposals](docs/sustainability.md) are affordable. Publish unknowns
   alongside results. A 90-day cohort may need more time to mature.

These are planning windows from pilot kickoff. Start with one engineering
experiment and one partner activity at a time. Revisit the sequence quarterly.
As a starting budget, reserve 30% for reliability and security, 25% for adoption
and migration, 20% for delivery and governance, 15% for operations and upgrades,
and 10% for sustainability. Interrupt that allocation for urgent fixes.

## Release horizons

- **1.x** — stabilize existing sites and ship compatible improvements as they
  are ready. Measure acknowledgement, downstream state and open-page behavior
  separately. The [delivery guide](docs/right-everywhere-provably.md) distinguishes
  shipped transports from proposals.
- **2.0** — coordinate necessary breaking changes. Apply the
  [release checklist](docs/release-lifecycle.md) before scheduling the major.
  Independent adoption is a success measure. A missing pilot or sales target
  cannot hold a necessary fix.
- **Beyond 2.0** — use integration results to choose client helpers and
  transports. Require multi-node measurements and independent verification
  before promising governed delivery at greater scale.

## Issue priorities

Assign exactly one priority to every open issue. Missing priority means
awaiting triage. Preserve area, severity and disposition labels separately.

| Label | Which work belongs here? |
|---|---|
| [P0](https://github.com/The-Verscienta/kiln_cms/issues?q=is%3Aissue+is%3Aopen+label%3AP0) | Core workflow blocked, data loss or release blocker. A named strategic experiment in the Now column can also be P0. Handle active incidents first. |
| [P1](https://github.com/The-Verscienta/kiln_cms/issues?q=is%3Aissue+is%3Aopen+label%3AP1) | Material correctness, reliability or adoption work to plan in the current cycle. |
| [P2](https://github.com/The-Verscienta/kiln_cms/issues?q=is%3Aissue+is%3Aopen+label%3AP2) | Useful improvements, secondary workflows and bounded follow-ups without a current commitment. |
| [P3](https://github.com/The-Verscienta/kiln_cms/issues?q=is%3Aissue+is%3Aopen+label%3AP3) | Minor polish, longer-term ideas and deferred options. |

Reassess when impact, frequency or dependencies change. A priority neither
schedules a release nor lifts a `frozen` or `wontfix` decision. Report security
concerns through the [private process](https://github.com/The-Verscienta/kiln_cms/security/advisories/new).
