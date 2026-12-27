# Spike: Real-time collaborative editing (CRDT research)

> **Production status: disabled — prototype.** CRDT co-editing (simultaneous
> typing in one rich-text block) is gated on `config :kiln_cms,
> :collab_prototype`, which is on only in `config/dev.exs` and
> `config/test.exs` (`config/prod.exs` pins it off). A production build refuses `/ws/collab` joins, so editors
> get presence, soft field locks and a conflict banner — not live co-editing.
> [#1324](https://github.com/The-Verscienta/kiln_cms/issues/1324) clarified the
> prototype status. Enabling it in production remains a separate decision.

**Issue:** #61 ([Stretch] Real-time collaborative editing — CRDT research).
**Status:** research spike / feasibility doc — the prototype it recommended was
**built and tested, and ships disabled** (see the banner above and §6
*Prototype findings* at the end): `y_ex`
is a dependency, `KilnCMS.Collab.Crdt` holds one authoritative Yjs doc per open
document, `KilnCMS.Collab` applies block ops and prose patches server-side over
one `DocumentEvent` substrate, and `Phoenix.Presence` drives
[multiplayer preview](multiplayer-preview.md) (which *is* on in production).
Read this for the CRDT reasoning and the options that were rejected, not for
the current design.
**Decision context:** D5 in `KilnCMS_Project_Plan.md` — *"Ship single-active-editor
with Phoenix Presence indicators. CRDT/Yjs collaborative editing fights LiveView's
server-authoritative model and is firmly post-v1 research."* This document is that
research.

## TL;DR

- **Is true multi-user editing feasible on this stack? Yes** — via Yjs CRDTs,
  with the BEAM as a first-class Yjs node (`y_ex`) over a Phoenix Channel, and
  TipTap's official Yjs binding (`@tiptap/extension-collaboration` +
  `y-prosemirror`) on the client. No Node sidecar strictly required.
- **But it's a real subsystem, not a feature** — it changes who owns the editor
  state (client/CRDT, not the LiveView server loop), adds a CRDT⇄Ash persistence
  boundary, and creates a second history alongside AshPaperTrail. That's exactly
  the LiveView tension D5 flagged.
- **Recommendation:** keep **locked single-editor for v1**, but **harden it now**
  with optimistic-concurrency conflict detection (cheap, removes today's silent
  last-write-wins). *(Since implemented — PR #81 + #137; see §1.)* Pursue full CRDT
  **post-v1, phased**: first rich-text-within-a-block (lower risk), then the block tree.
- **Smallest next step:** a throwaway prototype of one rich-text block synced
  between two browsers via `y_ex` over a Channel — to de-risk `y_ex` maturity and
  the CRDT⇄Ash persistence boundary before committing.
  *(Since built — see §6 below: the prototype landed behind the
  `:collab_prototype` flag and both risks are now measured.)*

---

## 1. Where we are today

KilnCMS already has the *scaffolding* for collaboration but **no sync protocol or
conflict resolution**.

| Capability | Status | Where |
|---|---|---|
| "Who's editing" presence | ✅ | `KilnCMSWeb.Presence` (`editing:{kind}:{id}`) |
| Remote cursor / field-focus badges | ✅ (coarse, field-level) | `ContentEditorLive` `broadcast_cursor/2` |
| Live preview (editor → preview window) | ✅ one-way | `content_preview:{kind}:{id}` PubSub |
| Advisory field locks | ⚠️ advisory only | lowest-user-id "owns" a field; inputs go readonly **but still submit** |
| Debounced autosave (drafts) | ✅ | 2 s debounce → `AshPhoenix.Form.submit` |
| Version history | ✅ | AshPaperTrail, full `blocks` snapshot per save |
| **Concurrency control** | ✅ optimistic lock (PR #81) | `optimistic_lock(:lock_version)` on `:update`/`:autosave`; editor surfaces a conflict banner + reload flow on `StaleRecord` |
| **Edit merging** | ❌ **none** | the entire `blocks` array is replaced on save; a stale save is *rejected*, not merged |

**The crux for CRDT feasibility is the save/sync mechanism:**

- Rich text lives in a TipTap editor (`@tiptap/core@^2.11`, StarterKit) whose
  `onUpdate` mirrors `editor.getHTML()` into a hidden input, debounced 300 ms,
  which triggers `phx-change="validate"`. **TipTap state never leaves the
  browser** except as final HTML.
- A document is `attribute :blocks, {:array, KilnCMS.CMS.Block}` — an **embedded
  JSON tree** (D3): each `Block` has `type`, `content` (TipTap HTML or string),
  `data`, `order`, `children`. Saved **wholesale** on each `:update`.
- Two editors on the same draft both submit full form state; the second save
  silently overwrites the first. Field locks are UI hints, not enforcement.

So today's model is **co-presence without co-editing**.

## 2. Why this is genuinely hard here

Two independent conflict layers, plus a framework-fit problem:

1. **Block-tree structure** — insert/delete/reorder/nest blocks. Needs a
   list/array CRDT (Yjs `Y.Array`) or OT on the tree.
2. **Rich text inside a block** — concurrent character edits within one
   `rich_text` block. Needs a sequence CRDT for ProseMirror (`Y.XmlFragment` via
   `y-prosemirror`).
3. **LiveView is server-authoritative** (D5's point). LiveView's model is
   "client sends events → server computes new DOM → diff down." Collaborative
   text editing wants the **client** to own the editor buffer and exchange ops
   peer-ish/asynchronously. You don't run a CRDT *through* the LiveView render
   loop; you carve the editor out (a `phx-update="ignore"` island) and let
   LiveView orchestrate the *session and persistence*, not the keystrokes.

A naive "broadcast each block's HTML over PubSub and last-write-wins" is **not**
collaboration — it loses data the moment two carets are in the same block.

## 3. Approaches evaluated

### A. Harden locking (single active editor) — *not collab*
Make the advisory lock a real soft-lock: first editor gets write access, others
are read-only with a "request control / take over" affordance. Cheap, honest, no
data loss.
- **Effort:** S. **Risk:** low. **Delivers:** safety, not concurrency.

### B. Optimistic concurrency (conflict *detection*) — *✅ implemented (PR #81)*
Add a monotonic `lock_version` (or compare `updated_at`) to the content `:update`.
If the record changed since the editor loaded it, reject the save with a
"someone else edited this — reload/merge" prompt instead of silently clobbering.
- **Effort:** S–M. **Risk:** low. **Delivers:** eliminates silent last-write-wins
  (the worst current behavior) without any CRDT. **Good v1 hardening regardless
  of the collab decision.**

### C. Operational Transforms (OT) — *not recommended*
Server transforms concurrent ops against each other (Google-Docs-classic). Correct
OT is notoriously hard to implement and test; the ecosystem has largely moved to
CRDTs. No mature Elixir OT stack. Skip.

### D. CRDT (Yjs) — *the real collaborative path*
Yjs is the de-facto standard; TipTap ships first-class support. Two scoping
sub-variants:

- **D1 — rich text only.** Each `rich_text` block becomes a Yjs-backed TipTap
  instance (`@tiptap/extension-collaboration` + `CollaborationCaret`). The block
  *tree* (add/remove/reorder) stays in LiveView with hardened locking (A/B).
  → Solves the most common real conflict (two people in the same paragraph) with
  the smallest blast radius.
- **D2 — whole document.** Model the entire document in one Yjs doc: a `Y.Array`
  of blocks, each rich block holding a `Y.XmlFragment`. Full Notion/Storyblok-style
  concurrent structural + text editing.
  → Maximum capability, maximum complexity (tree CRDT semantics, nested blocks,
  schema mapping).

**Transport & authority for Yjs (independent of D1/D2):**

| Option | What it is | Fit for KilnCMS |
|---|---|---|
| **`y_ex` on the BEAM** | Elixir Rustler NIF over the Rust `y-crdt`. The BEAM holds the authoritative `Y.Doc`, relays updates over a **Phoenix Channel**, and persists. | **Best fit** — no extra service (D2 minimal-ops), reuses Ash policies at channel join, BEAM clustering scales without Redis. **Risk: `y_ex` is young** ("in development; some APIs unimplemented"). |
| **Hocuspocus (Node sidecar)** | Official TipTap Yjs backend (`@hocuspocus/server`). | Proven and turnkey, but adds a **Node service + its own auth/persistence** — cuts against the Postgres-centric, minimal-ops stance (D2). Good fallback if `y_ex` proves immature. |
| Pure client P2P (WebRTC) | No server authority | Rejected — auth, persistence, and NAT issues; not suitable for a CMS. |

## 4. Recommended architecture (when pursued, post-v1)

Phased **D1 → D2**, with **`y_ex` on the BEAM**:

```mermaid
flowchart LR
  subgraph Browser A
    TA[TipTap + Collaboration\n y-prosemirror] --- YA[Y.Doc]
  end
  subgraph Browser B
    TB[TipTap + Collaboration] --- YB[Y.Doc]
  end
  YA <-- "Yjs updates + awareness\n(binary)" --> CH
  YB <-- "Yjs updates + awareness" --> CH
  subgraph BEAM
    CH[Phoenix Channel\n collab:doc:{id}] --> YDOC[(y_ex authoritative Y.Doc)]
    YDOC -- "debounced checkpoint" --> MAT[Materialize → Ash blocks HTML]
    MAT --> ASH[(Ash :update → AshPaperTrail version)]
    PRES[Awareness ↔ Presence cursors]
  end
```

Key design commitments:

- **Editor island.** The collaborative editor lives in a `phx-update="ignore"`
  region; LiveView owns mount/teardown, the version sidebar, workflow buttons,
  and the **persistence boundary** — not keystrokes.
- **Ash + AshPaperTrail stay the source of truth for durable history.** The Yjs
  doc is the *live session state*. On a **debounced checkpoint** (idle N seconds,
  or explicit "Save"/blur), the server materializes the Yjs doc → block HTML →
  one `:update` → one PaperTrail version. **Do not version per keystroke** (would
  swamp PaperTrail and the existing 2 s autosave path).
- **Awareness replaces the cursor hack.** The Yjs Awareness protocol carries
  cursors/selections/names/colors; fold our existing Presence "who's editing"
  into it (or keep Presence for the roster, Awareness for carets).
- **Authz at the seam.** Reuse Ash policies when a client joins `collab:doc:{id}`
  (must be an editor with access; published-vs-draft rules still apply).
- **Block model mapping.** `Block` (D3 embedded JSON) ⇄ `Y.Array` entries;
  `rich_text` HTML ⇄ `Y.XmlFragment` through the ProseMirror schema. Round-trip
  fidelity of HTML↔ProseMirror is a known sharp edge to validate.

## 5. Tradeoffs, risks, open questions

- **Framework tension (D5).** This permanently changes the editor from
  "LiveView renders everything" to "LiveView orchestrates a client-owned CRDT
  island." Acceptable and well-trodden, but it *is* a philosophical shift for the
  editor surface.
- **Two histories.** Yjs has its own update log; AshPaperTrail has durable
  checkpoints. Define the contract: Yjs = ephemeral live session, PaperTrail =
  named restorable versions. Decide GC of Yjs update history and whether a Yjs
  snapshot is persisted between sessions (for offline/reconnect) or rebuilt from
  the last Ash version on each session.
- **`y_ex` maturity is the #1 technical risk.** It's promising (BEAM-native, no
  Redis) but young. Mitigation: prototype early (§7); fallback is Hocuspocus.
- **Persistence boundary correctness.** Materializing CRDT → HTML → blocks must
  be deterministic and not fight autosave. Likely need to *replace* the current
  per-block autosave with a single session-level checkpoint while collab is active.
- **Schema/round-trip fidelity.** TipTap StarterKit ↔ block `data`/`children`
  (images, embeds, columns, nesting) need a clean ProseMirror schema; custom block
  types complicate the Yjs document shape (D2 especially).
- **Undo/redo** becomes per-user (Yjs `UndoManager`), not global — a UX change.
- **Offline/merge** is a Yjs strength but expands scope (PWA, local persistence).
  Out of scope for first cut.
- **Testing.** Concurrent-edit correctness is hard to unit-test; needs
  multi-client integration harnesses. Budget for it.
- **Scaling.** Single authoritative `Y.Doc` per document lives in one process;
  fine for realistic editor concurrency (handful per doc). BEAM clustering +
  `:global`/Horde for process placement if multi-node.

## 6. Decision matrix

| Approach | Real concurrency | Data-loss safe | Effort | New infra | Fits D2 minimal-ops | Verdict |
|---|---|---|---|---|---|---|
| A. Harden locking | No | Yes | S | none | ✅ | v1 option |
| **B. Optimistic concurrency** | No | **Yes** | S–M | none | ✅ | **✅ Done (PR #81)** |
| C. OT | Yes | Yes | XL | none | ✅ | Reject (cost) |
| **D1. CRDT rich-text** | Yes (text) | Yes | L | `y_ex` (or Hocuspocus) | ✅ with `y_ex` | **Post-v1, first** |
| D2. CRDT whole-doc | Yes (full) | Yes | XL | `y_ex` (or Hocuspocus) | ✅ with `y_ex` | Post-v1, later |

## 7. Recommended next steps

1. **Now (v1 hardening, independent of collab):** implement **Approach B** —
   `lock_version` on content `:update`, surface a conflict in `ContentEditorLive`
   instead of silent last-write-wins. Keep hardened single-editor locking (A).
2. **De-risk spike (timeboxed, throwaway):** one `rich_text` block, two browsers,
   synced through **`y_ex` over a Phoenix Channel** with TipTap Collaboration +
   awareness carets. Success criteria: concurrent typing converges; a server-side
   **debounced checkpoint** materializes the Yjs doc → block HTML → one Ash
   `:update` → one PaperTrail version. Explicitly evaluate `y_ex` API gaps.
3. **If the spike passes:** productize as **D1** behind a feature flag (collab
   editing per document), Awareness-based cursors replacing the field-focus hack.
4. **Later, if demanded:** extend to **D2** (whole-document `Y.Array`), tackling
   nested/custom blocks and the full ProseMirror schema.

If the `y_ex` spike reveals blocking gaps, fall back to a **Hocuspocus sidecar**
for D1/D2 and accept the extra service — re-weighing against D2's minimal-ops goal.

## Sources

- [satoren/y_ex — Yjs port for Elixir](https://github.com/satoren/y_ex) (Rustler NIF over Rust `y-crdt`)
- [Yrs Elixir bindings — Yjs community](https://discuss.yjs.dev/t/yrs-elixir-bindings/2826)
- [Building collaborative real-time interfaces in Phoenix LiveView with CRDTs](https://dev.to/hexshift/how-to-build-collaborative-real-time-interfaces-in-phoenix-liveview-with-crdts-2iop)
- [TipTap — Collaborative editing (Hocuspocus)](https://tiptap.dev/docs/hocuspocus/guides/collaborative-editing)
- [Yjs ↔ ProseMirror / TipTap bindings (`y-prosemirror`, `y-tiptap`)](https://docs.yjs.dev/ecosystem/editor-bindings/tiptap2)
- [Hocuspocus — self-hosted Yjs collaboration backend](https://tiptap.dev/docs/hocuspocus)
- [Yjs](https://github.com/yjs/yjs)

## 6. Prototype findings (2026-07 — scoping D1, `:collab_prototype` flag)

The recommended prototype was built and verified end-to-end in a live browser
(bidirectional convergence between the TipTap editor and an independent Yjs
client over the channel). Where it lives:

| Piece | Where |
|---|---|
| Authoritative Y.Doc per document | `KilnCMS.Collab.Crdt.DocServer` (Registry + DynamicSupervisor; idle shutdown) |
| Transport | `KilnCMSWeb.CollabChannel` over `/ws/collab` (`CollabSocket`, Phoenix.Token-gated, editor-minted; every join additionally authorizes the document as the token's user under the connection's org — #655) |
| Client | `assets/js/collab.js` (one shared Y.Doc + channel per document; ~70 LOC provider) + TipTap `Collaboration` per rich-text block, one `XmlFragment` per block |
| Flag | `config :kiln_cms, :collab_prototype` — on in dev/test, off in prod; joins refuse when off |
| Ceiling | `config :kiln_cms, :collab_max_documents` (default 500) — concurrent open documents across the deployment, since each doc server pins a Yex NIF document and lingers ten minutes past its last client. Over it, joins are refused with `unavailable` and the client falls back to solo editing with autosave (#676) |

Findings against the §3 risks:

1. **`y_ex` maturity: no longer a blocker.** v0.10 ships precompiled NIFs (no
   Rust toolchain), and the whole prototype needed only four calls
   (`Doc.new/0`, `apply_update/2`, `encode_state_as_update/1,2`,
   `encode_state_vector/1`). Convergence, divergent-edit merge, and
   minimal-diff encoding all verified in ExUnit with real binary updates.
2. **The BEAM-as-Yjs-node architecture is small.** DocServer + channel +
   socket is ~250 lines total; the re-used Phoenix machinery (channels,
   tokens, supervision) did the heavy lifting, exactly as §4 hoped.
3. **TipTap gotcha:** the `Collaboration` extension silently ignores the
   Editor `content` option — first-peer seeding must be an explicit
   `setContent` after mount (gated on `peers == 1` + empty fragment; the
   join reply carries both).
4. **The persistence boundary — option (a) implemented: single-persister
   election.** Under active collab, only the lowest-user-id editor present
   autosaves (the same deterministic election as the advisory field locks; no
   coordination needed). Because the persister's TipTap mirrors *remote* CRDT
   edits into its own form, its autosave persists everyone's typing; the
   others show a "Synced live — co-editor saves" indicator, and take over
   persistence automatically when the persister leaves. Remaining edges: a
   non-persister's *explicit* Save while the persister holds pending edits
   still lands on the conflict banner (rare, and the banner flow is correct);
   a tab whose rich-text blocks could not join the room and fell back to
   single-user editors (#2772) is marked `solo` in presence and stands out
   of the election (#3387): it still shows in the roster, but its form holds
   none of the room's text. A user counts as a candidate while **any** of
   their tabs is in the room. The room's checkpoint (item 8) does not wait
   for a solo tab, which never joins the room, so the two can race: the
   checkpoint replaces the bodies the solo tab saved before it with the
   room's text (the solo save stays in the version history), and the solo
   tab's next save meets the conflict banner. That race is known and not
   fixed; and option (b) — server-side checkpoint materialization — remains the
   deeper long-term answer (needs a ProseMirror-schema render step, since an
   `XmlFragment` serializes to prosemirror-node XML, not HTML).
5. **Awareness carets: built.** Remote collaborators render as a colored
   caret + initials label inside the text (TipTap `CollaborationCursor` over
   `y-protocols` awareness, relayed by the same channel; a newcomer's
   `"awareness_request"` makes existing carets appear immediately). Initials
   and colors match the editor's presence-roster chips, which themselves now
   show two-letter initials + a live "N editing" count.
6. **Stable fragment identity: built.** Yjs fragments are now keyed by each
   block's **stable id** (blocks already carried a writable uuid primary key
   for restore/round-trip identity — verified: ids generate at write time and
   reads never mint them, so sessions can't diverge). A data migration
   backfilled ids into all pre-id stored rows (both legacy and union-envelope
   shapes, idempotent); truly id-less blocks fall back to the old positional
   key until their next blocks-carrying save.
7. **Y.Doc durability: built.** Doc servers lazy-restore their Yjs state from
   `collab_doc_states` on first use, checkpoint while dirty (15 s), and flush
   on shutdown (exits trapped, so idle stops and deploys both persist) — a
   restart mid-session no longer resets live docs, and late joiners restore
   full CRDT history. A hard kill loses at most one checkpoint interval of
   *history*; the prose itself is still safe via the autosave path. Dead
   sessions prune after 30 days. Persistence is config-gated off in the test
   suite (sandbox ownership), exercised by its own sync durability tests.

   A stored state that will not decode is neither applied nor overwritten
   (#2756). It used to crash the doc server on every attach, and the next
   checkpoint would have replaced bytes that may hold prose no record has.
   Now the row is renamed to `corrupt:<key>:<unix_ms>:<random>`, which no
   document resolves to, and logged at error with the key, the byte size and
   the decode error. The rename matches on the bytes that were read, so a
   valid row another server wrote in the meantime is left alone; if one is
   under the real key after the rename (written in between or just after),
   that row is restored instead. Otherwise the room starts empty: the record's
   blocks are untouched, because an empty fragment never materializes, and
   the first client to join seeds the room from the record. A quarantined row
   gets a fresh `updated_at`, so the existing prune removes it 30 days after
   the quarantine. To inspect them:

   ```sql
   SELECT doc_key, octet_length(state), updated_at
   FROM collab_doc_states
   WHERE doc_key LIKE 'corrupt:%';
   ```
8. **Server-side checkpoint materialization: built** (§6.4's option (b) —
   the last item). `Crdt.Materializer` reassembles a fragment's
   ProseMirror-node XML into the TipTap JSON document the browser would have
   pushed and converts it with `PortableText.from_tiptap/1`: the node/mark set
   is closed and the tag names are already TipTap's, so a total mapping
   (unknown nodes degrade to their children) replaces the feared JS render
   step. `Crdt.Checkpoint` writes changed `body` back through the `:autosave`
   action when the **last client detaches** (and on server shutdown) — never
   while editors are present, so it can't race the elected client persister;
   drafts only; no-change checkpoints skip; a stale-record failure means an
   editor already saved the converged content. This closes the one gap client
   persistence couldn't cover: every editor crashing before their autosave
   debounce fired.

   Every update marks the write-back pending, independently of the 15 s
   checkpoint (#2756). The two used to share one flag check, so a client who
   rejoined before the previous checkpoint had run, typed and left (or was
   still attached at a deploy) left that prose in `collab_doc_states` and
   never in the record's blocks.

   > It materialized to **HTML in `legacy_html`** until #830's follow-up, which
   > meant it closed nothing: Portable Text is authoritative, so the cast nulls
   > `legacy_html` whenever a `body` is present, and the checkpoint's write was
   > discarded for every block the editor had ever saved. Going through the same
   > converter a client save uses is what actually makes this the net it claims
   > to be — and it stopped the second mark list from drifting, which had
   > already dropped every collaboratively-authored link.

   **The spike is fully graduated** — every item from §3's recommendation and
   §6's findings is implemented and tested. What remains is product surface
   (e.g. enabling the flag per deployment), not architecture.

## Why `y_ex` still ships in the production image

[#1324](https://github.com/The-Verscienta/kiln_cms/issues/1324) asked whether
`y_ex` — a Rust NIF the prod image carries for a prototype that is never enabled
there — could move to `only: [:dev, :test]` in `mix.exs`. **It cannot, not on its
own.** Checked and measured, 2026-09-12:

- `Crdt.Materializer` **pattern-matches Yjs structs**:
  `defp node_json(%Yex.XmlElement{} = el)` and `%Yex.XmlText{}`
  (`lib/kiln_cms/collab/crdt/materializer.ex:90`). Struct patterns are expanded
  at compile time, so a `MIX_ENV=prod mix compile` without the dep fails with
  `error: struct Yex.XmlText is undefined` — a hard error, not a warning.
- Even without those, `doc_server.ex`, `materializer.ex` and `checkpoint.ex` make
  ~20 remote `Yex.*` calls. Each becomes a "module Yex is not available"
  warning, and both `mix precommit` and CI compile with
  `--warnings-as-errors`.
- The flag is read at **runtime** (`Crdt.enabled?/0` is `Application.get_env/2`),
  so runtime gating is not the obstacle — compilation is.

Dropping the dep therefore also means keeping the collab tree out of the prod
`elixirc_paths`, and the tree is not isolated: `KilnCMS.Application` starts
`Crdt.Registry` and `Crdt.DocSupervisor` unconditionally and calls
`Crdt.max_documents/0` at boot (`application.ex:124`), `ContentEditorLive` calls
`Crdt.enabled?/0`, the publish-path change `Changes.CheckpointCollabRoom` aliases
`Collab.Crdt`, and the demo reset references `Crdt.DocSupervisor`. That is Theme F
work (see [content-editor-modernization.md](content-editor-modernization.md)),
not a packaging tweak — and if Theme F ships, the dep is wanted in prod anyway.
The NIF stays. Revisit only if the prototype is abandoned rather than graduated.
