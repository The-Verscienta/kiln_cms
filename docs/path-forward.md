# Path forward: right, everywhere, provably

**Status: active strategy · Reviewed 2026-12-18 against v1.17.0.**
The [roadmap](../ROADMAP.md) orders the work. The
[original release sequence](https://github.com/The-Verscienta/kiln_cms/blob/34f5a8f5bbf5b1ca013fde45d7b5be72443518ef/docs/path-forward.md)
preserves the October rationale and proposed version numbers. Several
capabilities arrived earlier than planned.

## Summary

Kiln is a self-hosted CMS for teams that must correct information across
multiple channels and show their work. A professional association changing
a safety notice needs to know who approved the correction, which pages
depend on it, and whether a downstream site still displays the old advice.

Prioritize governed publishing and timely delivery together. Then test
whether an independent team can adopt, operate and upgrade the system.
The [pilot plan](adoption-strategy.md) starts with associations, technical
publishers and health information teams. Their requirements are hypotheses
until the pilots report results.

## Where Kiln is today

| Question | Evidence | Limit |
|---|---|---|
| What did Kiln publish? | [Point-in-time reads](point-in-time.md), [signed manifests](provenance.md) and the [governance timeline](governance-dashboard.md) | A publication record cannot tell us which copy an individual saw. |
| Did an endpoint acknowledge withdrawal? | [56 staging withdrawals](benchmarks.md#live-delivery-unpublish-to-last-endpoint) reached one self-hosted webhook endpoint at p95 0.58 s. | HTTP success can precede a rebuild. Count missing and failed deliveries separately. |
| Did clients receive an event? | Server events shipped in 1.6 and [resumable SSE](api.md#change-feed-sse) in 1.9. At 10,000 loopback streams, the [benchmark](benchmarks.md) measured p95 196 ms to the last client parsing a publish event. | This excludes downstream rendering, real proxies and cluster behavior. |
| Can an independent team operate Kiln? | [Editor trials](benchmarks.md#editor-page-building-and-beta-feedback) measured page creation. | A successful task does not establish independent upgrades, retention or support cost. |

## The demo that proves it

1. Publish an approved correction on staging. Identify the changed revision
   and a page that embeds it.
2. Observe the webhook, purge and feed separately. Check the revision
   served by a cooperating consumer after its rebuild.
3. Withdraw the item. Include a receiver that acknowledges the event but
   deliberately keeps the old page. Record detection time and every target
   that remains stale, unsupported or unreachable.
4. Have a reviewer reconstruct the timeline using historical reads and
   provenance. Distinguish observed states from gaps in the evidence.

Steps 2 and 3 require [downstream verification](https://github.com/The-Verscienta/kiln_cms/issues/3951)
for a real deployment. The [guided exercise](https://github.com/The-Verscienta/kiln_cms/issues/3958)
can simulate consumers if it labels the simulation. A successful simulation
cannot serve as a production benchmark.

## What changes and what does not

Keep one application plus PostgreSQL as the baseline. Preserve the
[architecture decisions](architecture.md), [overlay contract](overlay-contract.md)
and opt-in ML build. Prioritize fixes for data loss and interrupted
publishing ahead of experiments. Assess new work by the observable result
for a publisher, consumer or operator.

### Toward a DXP: composable, not owned

Kiln supplies the content core of a [composable digital experience platform](cms-comparison.md#kiln-in-a-composable-dxp).
Leave customer profiles, identity resolution, journey orchestration and
marketing automation to integrations. Build reusable capabilities only
where an overlay cannot reasonably solve the problem. A personalized
variant must remain possible to withdraw and verify.

## Release plan overview

The following headings preserve links from the original plans. Only
changes to covered contracts determine when a major is needed. The
longer-term themes have no assigned release numbers.

### v2.0: Provable publishing

Review compatibility, upgrades, the correction recording and recovery
evidence together. The [release lifecycle](release-lifecycle.md) separates
breaking candidates from compatible work and describes what to rehearse.

### v3.0: Live delivery

The original [feed tracker](https://github.com/The-Verscienta/kiln_cms/issues/2050)
closed with a mixture of delivered and proposed work. Use the
[consumer guide](headless-consumer-guide.md) for supported behavior.
Evaluate Phoenix Channels and subscription helpers against real client
needs. Measure reconnects, withdrawals on open pages, dependent caches
and network fan-out before extending performance claims.

### v4.0: Governed at scale

Test independent offline verification of an exported record and measure
multi-node propagation. Explore stronger approval policies, external
witnesses and reader-side verification only with a partner who can
explain what decision the evidence would change.

## Frozen and deprecated

Treat investment and support as separate decisions. A supported feature
continues to receive fixes even when expansion is frozen.

| Classification | Decision rule | Examples |
|---|---|---|
| Strategic | Advance an observable correction or verification outcome. | Delivery, retractions, governance |
| Adoption-critical | Remove a documented obstacle to independent operation. | Migration checks, deployment, recovery |
| Maintained | Prioritize reliability, accessibility, security and compatibility. | Forms, mail, memberships, federation, social posting |
| Customer-driven | Record the requesting use case, why an overlay is insufficient, the smallest change and who will maintain it. | A production site needs a specific workflow extension |
| Experimental | State a review point and evidence for promotion or removal. | Collaborative editing, GraphQL subscriptions, optional semantic search |
| Deferred | Require a new decision and demonstrated demand before starting. | Managed hosting, a plugin marketplace, mobile administration |
| Deprecated | Document a replacement, migration and removal window under the contract. | See [deprecated surfaces](overlay-contract.md) |

Preserve existing freezes on feature expansion, including AI, experiments,
analytics and marketing pages. Review exceptions individually on the issue.
Name the affected user and evidence, document the decision and revisit it
at the next quarterly review. A frozen label takes precedence over a
priority or milestone. Existing runtime defaults and API guarantees stand.

## Risks and open questions

- **A fast acknowledgement hides stale pages.** Inspect downstream state
  before claiming a correction reached a site.
- **One maintainer becomes the only operator.** Rehearse a release with
  another developer and track every manual intervention.
- **A pilot succeeds only with heavy assistance.** Publish assistance
  hours, retention and abandonment reasons alongside success stories.
- **Support obligations exceed capacity.** Run the [sustainability experiments](sustainability.md)
  before offering service levels or extending patch windows.

Review these risks quarterly with pilot results and the issue backlog.
Defer expansion when the evidence is weak.
