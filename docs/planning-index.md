# Planning index

**Status: active index · Reviewed 2026-12-18.** Use this page to separate
current decisions from the assumptions a plan recorded when it was written.

| Question | Source of truth |
|---|---|
| Why choose this direction? | [Product strategy](path-forward.md) and [competitive comparison](cms-comparison.md) |
| What should we do next? | [Roadmap and priority rubric](../ROADMAP.md), [open issues](https://github.com/The-Verscienta/kiln_cms/issues) and [milestones](https://github.com/The-Verscienta/kiln_cms/milestones) |
| Which decisions still apply? | [Architecture index](architecture.md), [project decisions](../KilnCMS_Project_Plan.md) and [overlay contract](overlay-contract.md) |
| What shipped? | [Changelog](../CHANGELOG.md), [release tags](https://github.com/The-Verscienta/kiln_cms/releases) and the guide for the installed version |
| How do we measure progress? | [Benchmarks](benchmarks.md), [adoption](adoption-strategy.md) and [sustainability](sustainability.md) |
| What does an upgrade require? | [Release lifecycle](release-lifecycle.md) and [operator runbook](releasing.md) |

## Plan register

| State | Documents and how to use them |
|---|---|
| Active | [Test coverage](test-coverage-plan.md) tracks the current quality floor. The [backup plan](https://github.com/The-Verscienta/kiln_cms/blob/main/docs/plans/backups-updraft-plan.md) tracks staged work under [#2216](https://github.com/The-Verscienta/kiln_cms/issues/2216). Consult [backups](backups.md) for supported operations. |
| Partially shipped | [Forms](form-builder-plan.md) distinguishes delivered phases from proposals. [Content organization](content-organization-plan.md) identifies the deferred taxonomy change. |
| Shipped design records | [Dynamic types](dynamic-content-types-plan.md), [plugins](plugin-system-plan.md), [relationships](relationships-plan.md), [flexible content](https://github.com/The-Verscienta/kiln_cms/blob/main/docs/flexible-content-plan.md), [localization](field-level-localization.md) and [mail](direct-email-delivery-plan.md) explain choices behind the current features. |
| Optional or experimental | [Experiments](content-experiments-plan.md), [analytics](advanced-analytics-plan.md), [semantic search](semantic-search-plan.md) and [collaboration](collaborative-editing-spike.md) have different support and build requirements. Check the [stability table](overlay-contract.md) before adopting one. |
| Deferred | [Plugin registry](plugin-registry-plan.md) and [native mobile administration](mobile-admin-spike.md). See the [investment policy](path-forward.md#frozen-and-deprecated) before proposing extensions. |
| Historical | [1.0 roadmap](roadmap-1.0.md), [typed tree design](../kiln-cms-plan-v2.md), [implementation guide](kiln-v2-implementation-guide.md), [search roadmap](search-roadmap.md), [competitive gaps](competitive-gaps-todo.md), [differentiator ideas](differentiator-opportunities.md) and [P3 snapshot](p3-plan.md). Dates, priorities and estimates belong to their original planning cycles. |

The [dated plans and exercises](https://github.com/The-Verscienta/kiln_cms/tree/main/docs/plans)
include proposal history, walkthroughs and pilot designs. Read their opening
status and the linked issues before treating any checklist as outstanding.

## Keeping this useful

At each quarterly review, compare active plans with merged PRs, open issues
and tagged release notes. Resolve mismatches in the same change as the
affected plan. When a tracker closes with work remaining, identify the
delivered subset and link a successor or mark the rest deferred. Do not
interpret issue closure alone as proof that a capability shipped.

For a live check from the repository root, run this with an authenticated
GitHub CLI. It lists closed issues and merged or closed PRs still linked
in the active roadmap. Review each result before changing a plan. Keep
historical references in the register and design records.

```bash
grep -Eo 'github.com/The-Verscienta/kiln_cms/(issues|pull)/[0-9]+' ROADMAP.md |
  sort -u |
  while read -r link; do
    gh api "repos/The-Verscienta/kiln_cms/issues/${link##*/}" \
      --jq 'select(.state == "closed") | [.html_url, .title] | @tsv' || exit 1
  done
```

Keep historical URLs and decision numbers stable. State what superseded
an old plan at its top. Leave its original trade-offs available to readers.
