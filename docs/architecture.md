# Architecture and decisions

**Status: active index · Reviewed 2026-12-18.** Start with the numbered
decisions in the [project plan](../KilnCMS_Project_Plan.md). The historical
term *Kiln v2* describes a content model already in use. The 2.0 release
will be a compatibility decision under the [overlay contract](overlay-contract.md).

## Follow one correction

1. Phoenix handles the request. Ash actions, policies and tenant scope govern
   the write. See the [policy matrix](policy-matrix.md) and
   [multi-tenancy guide](multi-tenancy.md).
2. A document keeps its typed blocks as embedded data. Publishing compiles
   artifacts for each surface. An embedded reference can require other
   documents to be rendered again.
3. PostgreSQL holds durable state and Oban jobs. Phoenix PubSub carries live
   notifications. A consumer can follow the [change feed](headless-consumer-guide.md)
   or accept [webhooks](webhooks.md). The public delivery cache can keep
   [warm content available](resilient-delivery.md) through an outage.
4. Reviewers use [governance](governance-dashboard.md), [historical reads](point-in-time.md)
   and [provenance](provenance.md) to inspect publication history. A client
   that acknowledges an event may still be serving an older copy.

## Which decision applies?

| Decision | Current interpretation |
|---|---|
| D1–D2 | Use native PubSub and PostgreSQL. An extra shared cache requires a measured need. |
| D3, D9–D13, D15 | The embedded tree remains. Typed unions and the block DSL supersede the original single block shape. See [extending content](extending-content.md). |
| D4 and D17 | Compiled types coexist with runtime definitions using the shared Entry resource. [D17](dynamic-content-types-plan.md) qualifies the original compile-time-only rule. |
| D5 and D14 | Separate supported editing and history from [experimental collaboration](collaborative-editing-spike.md). A prototype does not change the supported release surface. |
| D6–D8 | Apply tenant scope, expose API operations deliberately and model content locales separately from UI translations. See the [API](api.md) and [localization](localization-workflows.md) guides. |
| D16 | Treat [semantic search](semantic-search-plan.md) as an optional build. Baseline deployments must work without ML. |
| D18 | Extend through the [plugin contract](plugin-system-plan.md). |
| D19–D21 | [Content organization](content-organization-plan.md) records the deferred taxonomy proposal separately from reference edges and tree placement. |
| D22–D23 | See the [relationship decisions](relationships-plan.md) for joins, reverse reads and writes. |

For later choices, consult the [architecture decision records](https://github.com/The-Verscienta/kiln_cms/tree/main/docs/decisions).
Their four-digit sequence is separate from the D numbers. Preserve earlier
reasoning when a decision changes. Link the successor, identify the affected
contract and document migration consequences in the release notes.
