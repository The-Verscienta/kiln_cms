# Differentiator Opportunities

**Status: historical proposals.** The priorities below are from the original comparison. Use the [roadmap](../ROADMAP.md) for current investment decisions.

Capabilities Kiln is uniquely positioned to ship — each is *near-free because a
component already exists*, and *hard for competitors because of their stack*.
That asymmetry is the point: these are not generic feature requests, they are
moves only Kiln can make cheaply.

Companion docs: [cms-comparison.md](cms-comparison.md),
[competitive-gaps-todo.md](competitive-gaps-todo.md).

Priority reflects value × cheapness-to-build. P1 = strongest / cheapest wins.

---

## 1. Publishing + newsletters + memberships (the "Ghost play") — [#337](https://github.com/The-Verscienta/kiln_cms/issues/337) `P1`

- [x] Subscriber segments (reuse the `audiences` read-axis) — shipped in #358
- [x] "Send this post as a newsletter to segment X" via the built-in MTA —
      shipped in #358; auto-send-on-publish via automation rules in #376
- [x] Optional paid-membership gating on content — shipped as #337 phase 2:
      subscription tiers, member-facing checkout, `/account` and join pages, and
      the paywall. Content carries one `audience`; `:public` is world-readable
      and anything else is gated, unlocked by an active subscription whose tier
      grants that audience. Gating is **per-site** — a membership bought on one
      site never unlocks another's content. See [memberships.md](memberships.md).

**The asymmetry:** Kiln already ships a **DKIM-signing, direct-to-MX MTA** — no
other headless CMS has native outbound email. Content → audience → inbox in one
system. This is the single most differentiated product move available.

## 2. Point-in-time / "time-travel" content API — [#338](https://github.com/The-Verscienta/kiln_cms/issues/338) `P1`

- [x] Expose "content/site as it was on date/version X" over the read API —
      Phase 1 shipped in #364 (`?as_of=<date>`); later phases in
      [point-in-time.md](point-in-time.md)
- [x] Leverage AshPaperTrail history + immutable fired artifacts — the #364
      implementation replays the last publish ≤ date and re-fires in `:preview`

**The asymmetry:** Full version history *and* immutable artifacts + a dependency
graph already exist. For regulated content (finance, legal, public health),
"what did our guidance say on this date, provably" is a compliance superpower.
Competitors render live from a mutable DB and can't do this without heavy
custom work.

## 3. RAG "ask your content" endpoint + AI content intelligence — [#339](https://github.com/The-Verscienta/kiln_cms/issues/339) `P1`

- [x] `/api/ask` — RAG over *published* content, policy-scoped (never leaks
      drafts) — Phase 1 shipped in #361: retrieval + cited sources, with a
      config-gated generation seam ([rag.md](rag.md))
- [x] Auto "related content", near-duplicate detection, AI auto-tagging — shipped
      as #339 phase 2 in `KilnCMS.Search.Related`, built entirely on the block
      embeddings that already index every document (D16): no new model, no
      external calls. `related_documents/2` (published only),
      `near_duplicates/2` (any state — editors want to catch draft duplicates),
      and `suggest_tags/2` (existing tags ranked by semantic similarity, minus
      those already applied).
- [x] Content-gap analysis ("users search for X; you have nothing about it") —
      `Related.content_gaps/2` over the zero-result half of the search-analytics
      log, surfaced as a **Content gaps** panel on `/editor/analytics`.

**The asymmetry:** Block-level embeddings (pgvector + Bumblebee) and ash_ai are
already in-house. Exposing them is almost free. Most CMSs bolt this on via
Algolia/OpenAI.

## 4. Cryptographically signed / provenance-verified content — [#340](https://github.com/The-Verscienta/kiln_cms/issues/340) `P2`

- [x] Sign published artifacts (C2PA-style) using existing signing infra —
      shipped in #368 ([provenance.md](provenance.md))
- [x] Consumer-verifiable "came from us, unaltered, at version N" — shipped in #368

**The asymmetry:** Artifact immutability *and* a DKIM signing key already exist.
In the AI-slop era and for regulated content, verifiable provenance is
genuinely novel — no CMS ships it natively.

## 5. "Stays up when the database doesn't" delivery — [#341](https://github.com/The-Verscienta/kiln_cms/issues/341) `P2`

- [x] Serve valid cached artifacts through a Postgres outage — shipped in #370
      ([resilient-delivery.md](resilient-delivery.md))
- [x] Make it an explicit, tested reliability guarantee — shipped in #370

**The asymmetry:** Delivery already reads *immutable cached artifacts*, not the
live tree, and BEAM supervision isolates failures. A reliability story Node/PHP
CMSs structurally cannot match.

## 6. Oban-backed editorial automation (a Directus Flows answer) — [#342](https://github.com/The-Verscienta/kiln_cms/issues/342) `P2`

- [x] No-code "when X happens, do Y" builder — shipped in #371
      (`/editor/automation`, [automation.md](automation.md))
- [x] e.g. on `in_review` → notify Slack; on `published` → fire newsletter +
      re-index — newsletter auto-send is an automation rule as of #376

**The asymmetry:** Oban + state machine + webhooks + PubSub + MTA already run in
production. Answers Directus Flows without embedding a new JS automation runtime.

## 7. Multiplayer live preview with presence — [#343](https://github.com/The-Verscienta/kiln_cms/issues/343) `P2`

- [x] Shared live-preview sessions (editor + stakeholder, same preview) —
      shipped in #372 ([multiplayer-preview.md](multiplayer-preview.md))
- [x] Cursors / presence via Phoenix.Presence — shipped in #372

**The asymmetry:** a CRDT collab prototype exists (dev-only — see
[collaborative-editing-spike.md](collaborative-editing-spike.md)), and
Phoenix.Presence makes shared *preview* near-trivial on top of presence that is
already on in production. Even Sanity charges enterprise money for real-time
collaboration features.

## 8. Compliance & governance dashboard — [#352](https://github.com/The-Verscienta/kiln_cms/issues/352) `P1`

- [x] Editorial audit trail view (who created/edited/approved, when)
- [x] Side-by-side version diffs per content item
- [x] Provenance reports (ties into #4 / #340) and point-in-time export (ties into #2 / #338)
- [x] Exportable trails (CSV/PDF/JSON) for review/regulatory scrutiny

All four shipped — #352 closed with the final phase in #427
([governance-dashboard.md](governance-dashboard.md)).

**The asymmetry:** AshPaperTrail history, the `history/` audit trail, and
self-service export already exist — this *packages* them into one governance
surface. Consolidates #2 + #4 + the existing audit trail.

**Framing note:** NOT a data-protection regime — laws like GDPR or HIPAA govern
*personal data*, not *published content about* a subject. The real value is
editorial / claim governance (traceable authorship, sourcing, approval), which
maps to advertising-claim scrutiny (e.g. the FTC) and expert-review workflows.

## 9. First-class static / edge export of fired artifacts — [#353](https://github.com/The-Verscienta/kiln_cms/issues/353) `P2`

- [x] Export immutable `:web`/`:json`/`:json_ld` artifacts to a static host /
      CDN — shipped in #369
- [x] Support air-gapped / edge-cached deploys from the artifact store — shipped in #369
- [x] Live CMS stays authoritative; static export is an *output surface*, not a
      fork — shipped in #369

**The asymmetry:** The firing engine already produces immutable pre-rendered
artifacts with precise dependency-graph invalidation — that *is* static
generation. Exporting to the edge is the only missing part. Overlaps with #5.

**Not Beacon:** AGENTS.md declines Beacon, and LiveView already server-renders
(SEO handled). This captures only the genuinely-missing kernel of the "hybrid
rendering" idea: static/edge export.

## 10. Front-end (in-context) editing on Kiln's own site — [#354](https://github.com/The-Verscienta/kiln_cms/issues/354) `P1`

Front-end editing is perpetually promised and rarely good because headless CMSs
are *decoupled from the front end* — they must inject an overlay into an app
they don't render and reverse-engineer which DOM element maps to which field
(Sanity stega, Storyblok bridge, Tina component wrapping — all require the front
end to cooperate).

**The asymmetry:** Kiln renders its own front end (LiveView serves the site), so
the decoupling problem largely disappears:
- LiveView holds a stateful socket — `phx-*` hooks send edits straight back →
  Ash write-through → re-render. No iframe bridge, no preview protocol.
- Kiln rendered the block, so it *knows* which field produced each region;
  blocks carry stable IDs. Element→field mapping is free.
- Write-through, policies, and paper-trail versioning are already native.

**Boundary:** editing targets the authenticated live-draft / preview surface
(`mode: :preview`); public delivery stays on immutable fired artifacts.

**The split (was the single "visual editing" gap #335):**
- **#354** — in-context editing on Kiln's own LiveView site (this — uniquely
  feasible, high value).
- **#355** — visual-editing bridge/SDK for *external* headless front ends.
  **Shipped** (once #330 landed): stega field-mapping + `_id` addressing in the
  annotated preview, an embeddable `bridge.js` overlay (click-to-edit →
  deep-link to the Kiln editor), a live-preview push socket, and a **Presentation
  console** (`/editor/presentation/:type/:slug`) that iframes the external front
  end for side-by-side inline editing. Kiln *enables* it; the external front end
  still opts in (embed the SDK) — inherent to headless. See
  [visual-editing-bridge.md](visual-editing-bridge.md).
- **#335** — drag-and-drop page building (layout composition).

Hard parts (feasible, not free): inline rich text (TipTap in-page), structural
add/reorder/delete, non-content chrome boundaries, concurrency (CRDT helps).

**Phase 1 (shipped):** an authenticated editor "edit mode" on the rendered page
at `/editor/site/:type/:slug` (`KilnCMSWeb.InContextEditLive`). It re-renders the
record from the live draft (never the fired artifacts), annotates each block with
its stable id, and makes heading / quote / rich-text regions `contenteditable`
(rich text via TipTap with a floating toolbar). Blocks can also be reordered in
place — drag-and-drop (SortableJS) or keyboard up/down, screen-reader announced.
Edits push back over the socket and write through the same Ash `:update` /
`:autosave` actions the block editor uses, so policies (#332) and paper-trail
versioning are native. Reachable via "Edit on page" from the structured editor.
Structural add/delete of blocks stays in the block editor / page-building (#335).

## 11. Tamper-evident audit log + editorial consent linking — [#356](https://github.com/The-Verscienta/kiln_cms/issues/356) `P1`

Extends the governance story (#340 signing, #352 dashboard) with two parts:

- [x] **Tamper-evident audit** — shipped. A document's version chain is hashed
      and anchored with a signed anchor at publish; `mix kiln.audit.checkpoint`
      writes anchors and `mix kiln.audit.verify` recomputes every anchored
      chain, exiting non-zero if anchored history was altered, deleted or
      reordered, or if an anchor signature no longer verifies. Edits newer than
      a document's latest anchor are covered at its next publish.
      **Operational note:** re-keying invalidates existing anchor signatures —
      each anchor records the `key_id` that made it.
- [x] **Editorial/authorization consent linking** — shipped: a Consent resource
      tied to content (expert-reviewer sign-off, subject/source release, source
      licensing), surfaced in the governance dashboard and able to gate publish.
      Scope is *cleared-to-publish* consent, **not** GDPR data-subject or cookie
      consent. See [editorial-consent.md](editorial-consent.md).

**Caution:** link to consent *references/metadata*, never store the sensitive
consent documents themselves (personal-data exposure).

**The asymmetry:** no mainstream CMS ties every item to a verifiable
authorization record with a tamper-evident trail. Pairs with #2, #4, #8.

## 12. Built-in GEO (Generative Engine Optimization) tooling — [#357](https://github.com/The-Verscienta/kiln_cms/issues/357) `P1`

Structure content so LLMs / answer engines cite it accurately.

- [x] `:llm` fired artifact surface (clean, chunked, extractable markdown)
- [x] `llms.txt` generation from the firing engine
- [x] Expanded schema.org/JSON-LD (`Article`, `FAQPage`, `HowTo`, `WebPage`, `ClaimReview`)
- [x] Citation/source metadata on claims (ties into #4 provenance)

All four shipped — #357 closed with the schema expansion in #422
([geo.md](geo.md)).

**Honest caveat:** GEO is unsettled — this maximizes *citability* (structure,
schema, clean surfaces, provenance); it does not guarantee an LLM cites you.

**The asymmetry:** Kiln already fires a `:json_ld` surface and has a multi-surface
firing engine + embeddings, so an `:llm` surface + llms.txt + schema expansion
are cheap here and hard for live-render CMSs.

---

> **Not filed — already shipped:** hybrid semantic + keyword search (RRF fusion +
> reranking), block-level embeddings, and faceted search already exist at
> `/api/search`. Only remaining refinements: enabling semantic in prod (EXLA/
> build-host constraint) and the multilingual model swap.

---

**Sequencing take (updated 2026-09):** all twelve have shipped, and each section's
issue is closed. That includes the two this section used to call
next: paid memberships (#337 Phase 2) and tamper-evident audit with consent
linking (#356). The RAG Phase 2 items (#339) are also done. What remains is
refinement on shipped foundations, in no particular hurry:

- id-addressable single-document history for point-in-time (#338, see
  [point-in-time.md](point-in-time.md), "Scope & later phases")
- semantic search in production (the EXLA build-host constraint) and the
  multilingual model swap, per the note above

What 1.0 needs is tracked in [roadmap-1.0.md](roadmap-1.0.md), not here.
