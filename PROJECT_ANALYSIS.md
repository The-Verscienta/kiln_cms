# KilnCMS project analysis

Analyzed: 2026-11-19  
Checkout: `docs/content-organization-plan-complete` at `0d12eab39`  
Project version in `mix.exs`: `1.6.0-rc.2`

## Executive summary

KilnCMS is a substantial, production-oriented Elixir/Phoenix/Ash content platform—not a small Page/Post CMS prototype. It combines:

- a LiveView editorial console;
- compile-time Ash content resources plus admin-defined dynamic content types;
- embedded, typed content blocks;
- workflow, versioning, working copies, scheduling, trash, and governance;
- immutable per-surface publishing artifacts;
- traditional server-rendered delivery plus REST, JSON:API, GraphQL, MCP, feeds, previews, and webhooks;
- Postgres-centric jobs, caching, search, tenancy, and observability;
- an unusually extensive test, CI, release, documentation, and security apparatus.

The strongest architectural idea is **firing**: publishing compiles a document into immutable `web`, `json`, `json_ld`, and related artifacts, and delivery serves those artifacts cache-first rather than rebuilding from the mutable content tree on every request. That gives KilnCMS a credible performance, auditability, and failure-isolation story.

The principal risks are **dependency currency**, **complexity concentration in a few very large modules**, and **maintaining a broad feature set with a single maintainer**. None of those makes the project unsound, but all three should be managed deliberately.

## Scope and current checkout

This was a read-and-verify analysis, not a refactor. The analyzed checkout was mid-release: the README describes stable `v1.5.1`, while `mix.exs:14` declares `1.6.0-rc.2`. That is plausible for a release-candidate branch, but status text should not be read as exact release metadata.

The working tree already contained unrelated changes before this report was written:

- deleted: `docs/plans/test`
- added: `usability-issues.md`
- untracked: `docs/plans/usability-test.md`

They were left untouched.

Repository size at analysis time, counting tracked files:

| Area | Count |
|---|---:|
| `lib/**/*.ex` | 1,173 files / 274,860 lines |
| ExUnit test files | 910 |
| Playwright specs | 44 |
| Ash/Ecto migrations | 222 |
| Markdown documentation files | 177 |

## What the project is now

Older planning material frames KilnCMS as a general-purpose Strapi/Sanity competitor. The newer direction in `docs/path-forward.md` is more specific: **a CMS for content that must be right, live, and provable**.

That product direction fits the implementation unusually well:

- publishing is a deterministic compile step, not just a status flag;
- public reads can use immutable artifacts;
- reference changes can trigger dependent re-fires;
- history, point-in-time reads, provenance, and governance are first-class;
- propagation records measure whether publish/withdrawal notifications reached their endpoints;
- the current roadmap explicitly prioritizes live delivery and governed publishing over further feature breadth.

The project is best understood as four cooperating layers:

1. **Editorial/model layer** — Ash domains and resources, role policies, workflows, custom fields, versioning, tenancy.
2. **Compile layer** — typed block normalization and `KilnCMS.Firing.Engine`, producing immutable surface artifacts.
3. **Delivery layer** — Phoenix controllers, LiveView, JSON:API, GraphQL, preview grants, cache-first artifact reads, feeds, sitemaps, webhooks, and CDN purge.
4. **Operations layer** — Oban, Cachex, native Phoenix PubSub, runtime config, backups, media processing, audits, Docker release images, CI, and overlay tooling.

## Architecture

### Domain and content modeling

The core domain is `KilnCMS.CMS` in `lib/kiln_cms/cms.ex:1`. It exposes actions through domain code interfaces and MCP tools instead of encouraging direct `Ash.create!/read!` calls.

Content behavior is centralized through the `KilnCMS.CMS.Content` macro in `lib/kiln_cms/cms/content.ex:5`. A resource using it receives the common content stack:

- embedded block tree;
- PaperTrail versions;
- draft → review → publish → archive state machine;
- scheduled publishing;
- soft-delete/trash;
- search fields and actions;
- SEO and scheduling attributes;
- custom fields;
- reference relationships;
- localization behavior;
- authorization policies;
- publishing and firing hooks.

Compiled content types remain thin. For example, `Page` is only a configured use of the macro in `lib/kiln_cms/cms/page.ex:1`.

The system is no longer purely compile-time-only, even though that earlier decision remains influential. `Entry` in `lib/kiln_cms/cms/entry.ex:1` is a shared generic resource for rows belonging to admin-defined `TypeDefinition`s. The practical model is therefore hybrid:

- compiled types such as Page and Post get their own modules/tables;
- dynamic types share the generic Entry storage and behavior;
- both reuse the same content macro and workflow semantics.

That is a reasonable evolution, but it should be documented as a deliberate hybrid wherever older docs still imply compile-time types are the whole model.

### Blocks and typed content

The old generic embedded block model has evolved toward typed blocks behind the v2 architecture. The content tree remains embedded and atomically versioned, but blocks can be represented as typed union values with `_type` and `_version`, upcasting, renderers, and search projections.

This is a strong fit for a CMS because it preserves atomic document versioning while avoiding an untyped blob. The cost is complexity: the same conceptual block may pass through editor state, stored maps, typed structs, search projections, fired artifacts, API serialization, and upcast paths.

### Publishing and delivery

`KilnCMS.Firing.Engine` in `lib/kiln_cms/firing/engine.ex:1` is the compile step. It:

1. fills localized fallback fields;
2. converts stored blocks to typed blocks;
3. expands reusable fragments with cycle protection;
4. resolves custom/computed fields once;
5. renders each configured surface;
6. persists immutable `PublishedArtifact` rows;
7. refreshes search text and reference edges;
8. emits telemetry and fire notifications.

`KilnCMS.Firing.PublishedArtifact` in `lib/kiln_cms/firing/published_artifact.ex:1` stores one row per document/surface and is tenant-scoped by `org_id`.

`KilnCMS.Firing.Delivery` in `lib/kiln_cms/firing/delivery.ex:1` implements cache-first resolution. A warm record and warm artifact can be served without touching Postgres; during a database outage, warm content continues to answer and cold misses degrade to a controlled `503` instead of an exception.

The headless artifact endpoint is `lib/kiln_cms_web/controllers/artifact_controller.ex:1`. It handles surface selection, locale fallback, sparse fieldsets, reference expansion, preview grants, point-in-time reads, locked content, ETags, and analytics.

This is the project's most distinctive and well-formed architectural path.

### Web surfaces and request controls

`lib/kiln_cms_web/router.ex:1` is large but explicit. It separates pipelines for:

- browser and authenticated LiveView routes;
- editor and admin sessions;
- JSON:API and GraphQL;
- MCP;
- media upload/transform;
- preview;
- public delivery;
- forms, billing webhooks, ActivityPub, sitemaps, and probes.

The endpoint in `lib/kiln_cms_web/endpoint.ex:1` shows the same security posture: tenant resolution from the host, per-request CSP, trusted-proxy client-IP handling, Sentry scrubbing, CORS, explicit sockets, raw-body preservation for signed webhook providers, and upload download headers.

### Multi-tenancy and authorization

Tenancy is attribute-based around `org_id`, with host-to-organization resolution and both fail-open and strict test builds. Authorization is deeply integrated through Ash policies rather than being only route-level.

Notable controls include:

- admin/editor/viewer and more granular role membership;
- per-site organizations and memberships;
- API keys with read/write scope;
- TOTP, passkeys, SSO, password reset, remember-me, and session revocation;
- policy-coverage tests and a custom `mix kiln.authz.check` task for explained authorization bypasses;
- runtime policies on artifacts that delegate back to document readability;
- separate public, editor, system, delivery, and firing actors.

The authorization model is one of the codebase's strengths. Its main risk is that it is necessarily spread across resource policies, request plugs, system actors, and tenancy modes, so future changes should continue to be behavior-tested rather than reviewed only at the route level.

### Real-time, jobs, and optional infrastructure

The design intentionally keeps the required runtime small:

- PostgreSQL is the only default service;
- Oban uses Postgres;
- Phoenix PubSub is native/in-BEAM;
- Cachex/ETS provide local caches;
- Dragonfly, Meilisearch, and MinIO are optional profiles in `docker-compose.yml:1`;
- Bumblebee/Nx/EXLA semantic-search dependencies are omitted unless `KILN_ML=1`.

`lib/kiln_cms/application.ex:1` supervises bounded caches, rate-limit stores, media transform gates, task supervisors, collaboration registries, Oban, PubSub, and optional embedding/reranking services.

Oban queues are workload-separated in `config/config.exs:17` so firing, search, mail, newsletters, billing, media, webhooks, scheduling, federation, push, backups, and default jobs do not all compete for one pool.

This is a good fit for the self-hosted product promise. The trade-off is that warm-cache resilience and several budgets are node-local; multi-node behavior depends on clustering, explicit cache-busting, and deployment configuration.

### Overlay/plugin architecture

KilnCMS is consumed as a source overlay rather than as a Hex package. `projects/README.md:1` explains the contract: a downstream project adds an Ash domain under `projects/<name>/`, registers it through config, optionally adds plugin dependencies through `config/project_deps.exs`, and builds with `PROJECT=<name>`.

The overlay contract in `docs/overlay-contract.md:1` is unusually explicit about covered, internal, off-by-default, and experimental surfaces. This is a major maintainability strength because it distinguishes public compatibility promises from implementation details.

The cost is operational sophistication: overlays must keep domain registration, migrations, resource snapshots, plugin dependency locks, and release pins synchronized. The project mitigates this with `mix kiln.update`, overlay-drift CI, plugin doctor checks, and an example overlay.

## Testing, quality gates, and release engineering

The quality infrastructure is substantially stronger than typical for a project of this age and staffing.

### Test layers

- ExUnit coverage spans domain, authorization, web controllers, LiveViews, APIs, search, governance, media, portability, jobs, and configuration.
- Playwright covers real browser journeys in Chromium, with selected WebKit checks for focus behavior and CSP semantics.
- Coverage is gated by `coveralls.json:37` at an 85.8% floor.
- Host-dependent tests are explicitly excluded by capability tags rather than silently skipped; `test/test_helper.exs:1` handles `pg_tools`, `qpdf`, `ffmpeg`, strict tenancy, calibration, and table-lock cases.

### CI

`.github/workflows/ci.yml:45` includes separate jobs for:

- compile, formatting, Credo, Sobelow, changelog, gettext, authz, migration, and toolchain checks;
- six test shards with merged coverage;
- Dialyzer;
- dependency audits;
- docs;
- JavaScript client and plugin SDK;
- browser E2E;
- strict-tenancy smoke tests;
- the optional ML build;
- overlay drift;
- release-image build;
- qpdf metadata stripping.

The release Dockerfile is similarly rigorous: pinned Elixir/OTP/Node/Debian versions, explicit libvips/qpdf/postgresql-client installation, runtime-config fragment copying, release module assertions, and optional ML builds.

This is excellent engineering discipline. It also means CI itself is a large system that needs maintenance.

## Security assessment

The design demonstrates strong security awareness:

- mandatory Ash authorization and policy coverage checks;
- tenant-scoped reads and writes;
- strict CSP variants per surface;
- auth and media upload rate limits;
- SSRF-safe outbound fetch abstraction;
- HMAC verification for outbound webhooks and signed provider callbacks;
- idempotency keys for writes;
- per-site secrets and configuration;
- metadata stripping for PDFs and A/V uploads;
- Sentry scrubbing for credentials and second-factor data;
- production guards against accidentally enabling dev routes.

No source-code vulnerability was identified in this pass, and no attempt was made to exploit any advisory.

However, the current dependency lock is not clean under the project's own Hex audit gate.

## Dependency findings

`mix deps.audit` passed with **no vulnerabilities found**.

`mix hex.audit` failed. The two commands query different advisory sources, and this project intentionally runs both. The Hex database reported seven advisories and one retired package against the current `mix.lock`:

| Package | Locked | Severity/status | Advisory summary |
|---|---:|---|---|
| `assent` | 0.2.13 | Critical | Sign in with Apple callback parameter can override verified ID token claims |
| `ssl_verify_fun` | 1.1.7 | Critical | Partial-label wildcard certificate match across a label boundary |
| `ecto` | 3.14.2 | High | Unbounded query-cache growth from interpolated JSON paths and splice lists |
| `ash_authentication` | 4.15.0 | Medium | `log_out_everywhere` may leave sessions valid after some password changes |
| `phoenix_html` | 4.3.0 | Medium | Attribute injection through unvalidated attribute names |
| `plug` | 1.20.3 | Medium | Multipart length limit does not account for all part/header framing |
| `jsv` | 0.23.0 | Low | Regex budget exhaustion can bypass `patternProperties` |
| `ash_sql` | 0.8.4 | Retired, security | Retired because of an Ecto query-cache issue; upgrade to 0.8.6 |

Relevant lock entries include `mix.lock:11`, `mix.lock:19`, `mix.lock:22`, `mix.lock:49`, `mix.lock:87`, `mix.lock:129`, `mix.lock:138`, and `mix.lock:159`.

These are dependency findings, not proof that every corresponding KilnCMS deployment path is exploitable. Exposure still depends on enabled features and call paths—for example, Apple SSO, multipart upload behavior, SSO/session handling, TLS clients, and query shapes. But because `mix.exs:982` includes both audits in `mix precommit`, the current checkout should be treated as failing its own security gate until the lock is refreshed or an advisory is explicitly analyzed and accepted.

## Local verification results

The following checks were run against this checkout:

| Check | Result |
|---|---|
| `mix deps.get` | Passed; installed locked dependency versions |
| `MIX_ENV=test mix compile --warnings-as-errors` | Passed |
| Focused tests on a fresh test partition: firing, artifact controller, policy coverage | **30 passed** |
| `mix deps.audit` | Passed |
| `mix hex.audit` | **Failed** on the dependency findings above |
| Default local `mix test` setup | **Blocked before tests** by local database drift |
| Full ExUnit suite | Not run |
| Full `mix precommit` | Not run |
| Playwright suite | Not run |
| Production deployment | Not tested |

### Local test database drift

The initial focused test command never reached ExUnit because the default `kiln_cms_test` database already had `field_definitions.max_sources` while the corresponding migration was marked down:

```text
AshPostgres.DataLayer: ERROR 42701 (duplicate_column)
column "max_sources" of relation "field_definitions" already exists
```

Running the same tests with `MIX_TEST_PARTITION=77` created a fresh partition database and passed all 30 tests. That strongly indicates stale/drifted local test-database state, not a broken fresh migration chain.

The temporary partition database was dropped after the run.

## Maintainability and complexity findings

### 1. A small number of modules carry too much behavior

The largest source files are:

| Lines | File |
|---:|---|
| 7,521 | `lib/kiln_cms_web/live/content_editor_live.ex` |
| 4,526 | `lib/kiln_cms/cms/content.ex` |
| 3,340 | `lib/kiln_cms_web/live/field_definition_live.ex` |
| 2,624 | `lib/kiln_cms_web/live/media_live.ex` |
| 2,402 | `lib/kiln_cms/search.ex` |
| 2,202 | `lib/kiln_cms/governance/chain.ex` |
| 2,173 | `lib/kiln_cms_web/components/content_editor/inspector_components.ex` |
| 2,115 | `lib/kiln_cms_web/live/editor_live.ex` |
| 1,628 | `lib/kiln_cms_web/components/layouts.ex` |
| 1,561 | `lib/mix/tasks/kiln.changelog.ex` |

The comments and docs in these modules are high quality, and the code is not disorganized. The issue is change surface: small feature edits can touch thousands of lines of surrounding behavior, increasing review cost, merge conflicts, and regression risk.

The two highest-value seams are:

- `KilnCMS.CMS.Content`: split policy, workflow, search, delivery/firing, custom-field, and localization injection into focused internal modules while preserving the public macro contract.
- `ContentEditorLive`: split mount/query state, field events, saving, preview, custom fields, and inspector concerns further into components or reducer modules.

Any split should preserve the documented overlay contract and should be done as behavior-preserving moves with existing tests, not as a redesign.

### 2. The architecture has several compiled shapes

There are separate build/test shapes for:

- normal fail-open tenancy;
- strict tenancy;
- optional ML dependencies;
- e2e;
- core without an overlay;
- example/project overlays;
- production release.

The project handles this better than most codebases, with dedicated CI legs and compile-time branching rules. Still, each shape can produce bugs the others do not see. The highest-risk seams are runtime-config fragments, optional semantic search, plugin registration, overlay migrations, and strict-tenancy foreign keys.

### 3. The feature surface is broader than the stated wedge

The current strategy explicitly says breadth should stop until live, governed delivery is proven. The codebase already includes newsletters, memberships, forms, federation, experiments, comments, social posting, AI assist, analytics, compliance, organization, and more.

That is valuable functionality, but it creates:

- more authorization states;
- more runtime config;
- more jobs and failure modes;
- more browser surfaces;
- more documentation;
- more release risk.

The path-forward document recognizes this. The practical recommendation is to enforce that prioritization mechanically: every non-wedge change should have to justify itself as a security fix, production-site need, defect fix, or required maintenance.

### 4. Live fan-out still needs measured hardening

`docs/benchmarks.md:94` contains useful live-blog measurements. Firing scales well in the measured setup, and one update does not unnecessarily re-fire its parent. But at 10,000 in-BEAM feed subscribers, publish p95 rose from roughly 36 ms to 357 ms because fan-out runs on the publish path.

That is already documented as issue #2083 and is the right kind of measurement. Before claiming large-scale live delivery, the project should move broad fan-out off the publish request path and publish socket/SSE numbers, not only in-process subscriber benchmarks.

### 5. The default local developer database can become difficult to reason about

The duplicate-column setup failure came from the local test DB, not a fresh schema. The suite's partition support handled it correctly, but a new contributor could interpret the error as a source bug.

A short troubleshooting note near the test setup docs—"if setup reports an existing column, recreate the test database or use a fresh `MIX_TEST_PARTITION`"—would make the failure less confusing.

### 6. Documentation is extensive but not uniformly current

The documentation system is a strength, especially decision records, runbooks, threat modeling, API contracts, and benchmark methodology. Some status blocks remain historical or release-specific by design.

Two examples in this checkout:

- README status says stable `v1.5.1`; `mix.exs` says `1.6.0-rc.2`.
- older project-plan status discusses earlier phases while the current code has moved substantially beyond them.

This is manageable because several docs explicitly label themselves historical, but reader-facing status should continue to point to the changelog, releases, and issue tracker rather than duplicating mutable state.

### 7. Single-maintainer risk is explicit and real

The README is transparent that the project has a bus factor of one. The mechanical mitigations—tests, CI, audits, release checks, and detailed rationale—are strong. They do not replace a second qualified reviewer for the highest-risk surfaces:

- authentication/session lifecycle;
- tenant resolution;
- policy bypasses;
- firing and artifact reads;
- signed governance/provenance;
- webhook and payment callbacks;
- release/overlay migrations.

For team adoption, a second maintainer or recurring external review of those paths matters more than more feature work.

## Performance posture

The documented measurements are better than the usual vague performance claims:

- fired artifact and by-slug reads measured below 7 ms p95 at 50 concurrent clients in the recorded v1 benchmark;
- JSON:API list reads measured around 40–43 ms p95 at 50 clients;
- search historically missed the 50 ms target under load;
- withdrawal-to-last-webhook endpoint measured 0.58 s p95 on the recorded single-endpoint staging setup;
- live-blog firing remained about 60–63 ms p95 up to 1,000 in-process subscribers, with 10,000 subscribers exposing the publish-path fan-out issue.

These numbers are specific about machine, dataset, concurrency, and caveats. They should be treated as dated measurements, not universal guarantees.

The most important performance risks to watch are:

- search under mixed load;
- cold sync/artifact cache behavior;
- reference-driven re-fire waves;
- live feed fan-out;
- per-node cache behavior under multi-node deployments;
- Oban database pressure during bulk operations.

## Deployment posture

Deployment is deliberately simple: one OTP release image plus Postgres, with optional services only when needed. The Dockerfile is production-aware and includes media/PDF tooling, health checks, release validation, and runtime-config fragments.

Strengths:

- expand/contract migration checks;
- release-image CI;
- `dev_routes` production guard;
- explicit health endpoints;
- boot-time config warning replay;
- backup tooling that exercises real `pg_dump`/`pg_restore`;
- optional telemetry, Sentry, Prometheus-style metrics, and OpenTelemetry;
- staged/preview environment support with data scrubbing.

Remaining operational complexity comes less from service count and more from the number of switches: tenancy modes, per-site integrations, optional ML, image backends, mail relays, SSO, push, federation, storage, demo mode, provenance, and feature gates. The per-concern runtime config fragments in `config/runtime.exs:74` are a good response to that complexity.

## Overall assessment

KilnCMS is technically mature, thoughtfully documented, and unusually disciplined for a single-maintainer project. Its strongest qualities are:

- a distinctive, coherent publishing model;
- serious authorization and tenancy work;
- production-grade CI and release gates;
- measured performance claims;
- detailed operational docs;
- explicit compatibility boundaries for downstream projects;
- a clear strategic move away from undifferentiated CMS breadth toward governed live publishing.

The project should not be mistaken for a lightweight CMS library. It is a large platform with substantial operational and cognitive scope. Its immediate health issue is the stale/vulnerable dependency lock reported by `mix hex.audit`; its longer-term health issue is controlling complexity in the editor, content macro, and roadmap.

## Recommended next actions

1. **Resolve the Hex audit failures.** Update the affected packages, verify feature-specific exposure, and run the relevant auth, upload, API, and SSO tests before a full precommit. Do not simply ignore advisories to make the gate green.
2. **Rebuild the default local test database.** The focused suite passed on a fresh partition; recreate `kiln_cms_test` or continue using a fresh partition to clear the local duplicate-column state.
3. **Run the full gates before the release candidate advances:** `mix precommit`, browser E2E, strict-tenancy, ML, overlay-drift, docs, and image jobs.
4. **Plan a behavior-preserving split of the largest modules.** Start with `ContentEditorLive` and the content macro; use module boundaries that follow behavior, not arbitrary line counts.
5. **Keep the roadmap wedge strict.** Prefer propagation, proof, live delivery, and reviewer-facing governance over additional peripheral features.
6. **Move large live fan-out off publish.** Address the documented 10,000-subscriber latency path before marketing high-connection live delivery.
7. **Keep publishing measurements fresh.** Treat `docs/benchmarks.md` as operational evidence tied to version and hardware, and re-run the key scenarios after delivery-path changes.
8. **Reduce toolchain workaround inventory over time.** The `httpc` patch, Tailwind re-signing, native dependency handling, and optional ML build are documented well, but each workaround should have an upstream removal condition.
9. **Add recurring second-review coverage for high-risk paths.** Authentication, tenancy, policy bypasses, provenance, firing, and release migrations are the best candidates.
10. **Keep mutable status out of long-lived prose.** Prefer one source of truth for release state and coverage numbers, and label historical plans clearly.

## Bottom line

KilnCMS has a strong architecture and a credible product wedge. The codebase demonstrates more rigor than breadth alone would suggest, particularly around security, testing, release safety, and delivery semantics. The current checkout is not clean under its own Hex security audit, and its size makes maintainability the main strategic concern. Fixing dependency currency first, then constraining feature growth and splitting the largest editor/domain modules, would provide the highest practical value.
