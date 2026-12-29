# Search Roadmap — specs

**Status: implementation history.** Check [benchmarks](benchmarks.md) for measured behavior and [system requirements](system-requirements.md) for the optional ML build.

Builds on the shipped keyword (`:search`, ts_rank + GIN), semantic
(`:search_semantic`, pgvector/HNSW), and hybrid (`KilnCMS.Search.hybrid/3`, RRF)
search. Each item below is specced to be independently buildable; suggested
phasing is at the end.

> **Status refresh (2026-07-03).** Hybrid is no longer dark-launched: it powers
> every `Search.global/2` content section (public `/search`, the ⌘K palette)
> with the rerank pass applied when enabled, works over any content type
> (dynamic entries included), and is exposed headlessly at `GET /api/search`
> (sectioned hits + public paths + safe highlights + "did you mean"). Since
> 2026-09-04 every hybrid hit also carries the fused `score` it was ranked by
> and the `legs` that returned it (`Search.hit_score/1`, `hit_legs/1`; on the
> API as `score`/`legs`), and `/api/ask` ranks its sources by that score across
> types rather than flattening sections in registry order.
>
> **Entity leg (2026-09-04, search-ranking report P2):** `hybrid/3` fuses a
> fourth, unconditional `:title` leg (`:search_title`) — records whose title
> the query contains, stemmed and at word boundaries under the locale's
> text-search config — at a weight above keyword + semantic together. The
> keyword leg's `plainto_tsquery` ANDs every lexeme, so a query naming two
> records ("pad thai tom yum") matched neither and returned whatever
> mentioned all four words; each named record now enters fusion at the top.
> Single-entity queries keep their rank 1 (the named record collects the leg
> on top of the legs it already led). The `<3`-hits fuzzy fallback is
> unchanged. Still open from that report: P3 (re-measure the semantic floor,
> apply it to semantic-only hits) and P7 (ask-only rerank knob).
>
> **Any-term fallback (2026-09-04, search-ranking report P4):** the
> keyword leg is `plainto_tsquery` — an AND of every lexeme — which fails
> closed on a query naming two records at once ("pad thai tom yum" matched
> neither) and on a question form (eight ANDed lexemes matched nothing, and
> the *vaguer* query then beat the precise one because the empty keyword leg
> un-suppressed the fuzzy title leg). `hybrid/3` now runs `:search_any` (the
> same lexemes ORed, built in SQL from `plainto_tsquery`'s own text form and
> ranked by how many terms a row matches) at weight 0.5 when the AND leg
> finds fewer than three hits on a multi-word query, fused as the
> `keyword_any` leg. AND stays primary; precise queries and one-word queries
> never run it. The safety net beneath the entity leg above: a record the
> query names by its whole title enters through that leg; one it names by a
> word of its title, or a question form, through this one.
>
> **Project types (2026-07-10, #296):** `Search.global/2`, `facets/2` and
> `suggest/2` derive their content sweep from the `ContentTypes` registry
> rather than a hardcoded Page/Post/Entry list — a content type a
> plugin/project registers on `:content_domains` joins global search, the
> `/api/search` sections, facet counts and "did you mean" automatically
> (its table must carry the shared `search_vector` column + trigger, #295).
>
> **Tail closed (same day):** the fuzzy trigram leg now joins the fusion at
> reduced weight when the keyword leg comes up short (#6 — typos return
> results, with "did you mean" naming the correction on sparse result sets);
> categories/tags are searchable and sectioned into `global/2`, the palette,
> and the API (#7); and `Search.facets/2` computes category/tag counts over
> the policy-respecting match set, surfaced as `GET /api/search?facets=true`
> and a category filter bar on the public `/search` page, with `:filters`
> threaded through both hybrid legs (#2). **The roadmap below is fully
> shipped** except #1's semantic-model caveat: `config :kiln_cms,
> KilnCMS.Search` already accepts any embedding model/dim (e.g. `bge-m3`,
> dim 1024) — switching is a config + re-embed decision, not a code gap.

Conventions: **Effort** S (<½ day) / M (½–1½ days) / L (2+ days). **Risk** is
implementation risk, not blast radius.

---

## 1. Locale-aware search  ·  Effort M–L · Risk M · *shipped*

**Status.** Shipped via the stored, trigger-maintained, locale-weighted
`search_vector` column (`kiln_regconfig/1` + `setweight`). Migration path and
rationale: [`search-tsvector-migration.md`](./search-tsvector-migration.md).

**Accent folding (#1628).** `kiln_regconfig/1` returns `kiln_<language>`
configurations, copies of the stock ones whose dictionary chain starts with
Postgres's `unaccent`, so every full-text leg folds diacritics on both the
indexed and the query side: `Zusanli` finds `Zúsānlǐ`, `creme brulee` finds
`Crème brûlée`. Han text is unaffected. Installed by the
`KilnCMS.Search.AccentFolding` custom extension (in
`KilnCMS.Repo.installed_extensions/0`), whose migration also rebuilds the
title-lexeme indexes and refolds the stored vectors of non-ASCII rows. The
trigram legs (autocomplete, the fuzzy fallback) compare characters and do not
fold.

**Problem.** `:search`, the `search_rank` calc, the GIN index, and
`:search_semantic` all hardcode `'english'` (`content.ex:181,247,525`). Content
now carries a `:locale` (i18n). Two bugs: non-English content is stemmed with
English rules, and results aren't scoped to a locale.

**Approach.**
- `KilnCMS.Search.Language.config/1` maps a locale → Postgres regconfig
  (`"en"→"english"`, `"fr"→"french"`, …, unknown → `"simple"` = no stemming).
- The functional GIN index can't take a per-row config (not `IMMUTABLE`).
  Replace the flat `search_text` + functional index with a **stored
  `search_vector tsvector` column**, populated by `Changes.SetSearchText` (or a
  generated column) using the row's locale config, indexed with a plain GIN.
  `:search`/`search_rank` then query `search_vector @@ ...` / `ts_rank(...)`
  with the *query's* locale config.
- Add a `locale` argument (default = config default) to `:search` and
  `:search_semantic`, applied as a filter.
- **Semantic caveat:** `bge-small-en-v1.5` is English-centric. True multilingual
  semantic ranking needs a multilingual model (e.g. `bge-m3`) — a separate
  config decision; the locale *filter* is independent and lands here.

**Touches.** `content.ex` (actions, calc, replace index with stored vector),
new `Search.Language`, `SetSearchText`, migration, config. Pairs with #5.

## 2. Faceted filtering  ·  Effort M · Risk L · *shipped (filter args on both legs + `Search.facets/2` counts + public filter bar)*

**Goal.** Combine search with filters: `category_id`, `tag_ids`, `author_id`,
`state`, `locale`, published-date range.

**Approach.**
- Add optional arguments to `:search` / `:search_semantic`; apply as `filter`
  expressions (tags via the existing `Tagging` relationship). `hybrid/3` passes
  the same opts to both legs.
- **Facet counts** (sidebar "Category (12)") are a second step: group-by
  aggregates over the match set — heavier, ship after basic filtering.

**Touches.** `content.ex` search actions, `Search.hybrid/3`, `cms.ex`
interfaces. Phase counts separately.

## 3. Highlighting / snippets  ·  Effort S–M · Risk L · *shipped (#38)*

**Status.** Shipped: a `highlight` calc (`ts_headline` over `search_text`, marking
matches with `<mark>`), rendered escape-safely via
`KilnCMS.Search.Highlight.to_safe_html/1` and surfaced in the admin search palette
(`/editor/search`). See [`search-tsvector-migration.md`](./search-tsvector-migration.md).

**Goal.** Show *why* a result matched — a snippet with the terms marked.

**Approach.**
- A `headline` calculation wrapping `ts_headline(config, search_text, query,
  'StartSel=<mark>, StopSel=</mark>, MaxFragments=2')`, loaded on demand.
- Snippet is over the denormalized `search_text` (concatenated plain text), not
  original blocks — fine for a results snippet.
- **XSS:** only `<mark>` is introduced; HTML-escape the source first / restrict
  delimiters and treat output as the single allowed tag.

**Touches.** `content.ex` (calc), optional default load on `:search`.

## 4. Headless exposure + autocomplete  ·  Effort M · Risk L–M · *shipped (incl. `GET /api/search` hybrid)*

**Problem.** Search is code-interface-only — **not** in GraphQL or JSON:API, so
external frontends can't use it.

**Approach.**
- GraphQL: add `queries do … end` to the Content `graphql` block exposing
  `:search` and `:search_semantic`. JSON:API: add `routes do … end`. Expose
  deliberately (D7), keyset-paginated.
- Hybrid isn't a single Ash action → expose via a thin Absinthe resolver (and/or
  a controller route) that calls `KilnCMS.Search.hybrid/3`.
- **Autocomplete:** a lightweight `:autocomplete` read action (prefix match,
  `to_tsquery(... :*)` or trigram on title), returning minimal fields, hard
  `limit`. Rate-limit public search (Hammer is already wired).

**Touches.** `content.ex` graphql/json_api blocks, a web resolver, router, rate
limit. Enables #10.

## 5. Field-weighted ranking  ·  Effort S–M · Risk L · *pairs with #1*

**Goal.** Title matches outrank body matches.

**Approach.** Build the stored `search_vector` with `setweight`: title `A`,
excerpt/SEO `B`, block body `C` (`setweight(to_tsvector(cfg, title),'A') || …`).
`ts_rank` then weights by section automatically. Strong synergy with #1 — both
want the same materialized vector, so build them together.

**Touches.** `SetSearchText` / generated column, `search_rank` calc.

## 6. Typo tolerance  ·  Effort M · Risk L · *shipped (fuzzy fallback leg in `hybrid/3` + sparse-result "did you mean")*

**Goal.** Match misspellings ("databse" → "database") and power "did you mean".

**Approach.** Enable `pg_trgm`; add a GIN trgm index on `title` (and optionally
`search_text`). Use trigram similarity as a **fallback leg** (when tsquery
yields few hits) or a low-weight third leg in `hybrid/3`. Suggestions via
`similarity()` ranking.

**Touches.** `Repo.installed_extensions`, migration, `hybrid/3` (optional leg),
an `:fuzzy`/suggestion action. The typo leg stays a `<3`-hits fallback at 0.5;
the exact-name case it was accidentally covering (a long question form starving
the keyword leg) is the unconditional `:title` leg's job now (status note above).

## 7. Broaden coverage  ·  Effort M–L · Risk L–M · *shipped (media + entries + taxonomy sections in `Search.global`)*

**Goal.** Search media (alt/caption/filename) and taxonomy (category/tag
name+description), not just Page/Post.

**Approach.**
- Add a `search_text` + `:search` to `MediaItem`; optional for `Category`/`Tag`.
- `KilnCMS.Search.global(query, opts)` queries each type and merges (RRF or
  per-type sections). Keep result shape tagged by type.

**Touches.** `media_item.ex` (+ taxonomy), a global facade. Feeds #10.

**Custom fields (#1585).** A custom field flagged `searchable` on its
`FieldDefinition` has its value appended to the record's `search_text`, after
the body, so the keyword legs find a record by a structured identity field —
a Chinese name, a Latin binomial — that the prose never repeats. Opt-in per
field: most `custom_fields` keys are numbers, enums and snapshots that would
only add noise. Text inside a list or map value (a list of common names) is
indexed, map keys and `id`s are not. Since 1.13 a Flexible content field can be
flagged too: its items are read through their item types' sub-fields, never an
item's `_id`, `_type` or `_settings` or a media or reference sub-field, and the
generic reading skips the `_`-prefixed keys of any map that has both `_id` and
`_type` ([Search a flexible field and read its history](extending-content.md#search-a-flexible-field-and-read-its-history)).
Flipping the flag, or deleting a flagged
field, re-fires the type's published documents so the index catches up; a
draft catches up on its next save. `names_record` is separate: it makes the
value a *name* (the alias leg's phrase match), not body text. It counts for the
records of the type that sets it, on that site: a field of the same name on
another type is not a name there unless that type sets it too (since 1.19).

A field flagged both `searchable` and `names_record` is stored once, wherever
its text first appears. If its value equals the record's SEO title, SEO
description, SEO keywords or excerpt, the text of one of its blocks, or an earlier
`searchable` field that is not a name, or an extractor (below) rewrites it, the
text is kept with that other text and not among the record's stored names.
The same holds for an Entry whose own type leaves the field unflagged when
another type flags a field of that name. Since #3760 the compound leg (a name
written spaced or joined differently) does not find a record by such a name:
its prefilter reads the stored names. The keyword legs still find the record
by the repeated text.

Every string is read as text, not markup: HTML tags are stripped and
entities decoded (`KilnCMS.PlainText.from_html/1`), so the snippet and the
embedding never see `<p>` or `&amp;`. A re-index (the flag flipped, a
`mix kiln.refire_all`) and an embedding write leave the document's
`updated_at` alone (`Changes.KeepUpdatedAt`): recomputing derived text is
not an edit.

A site can read its own fields with an **extractor**:

```elixir
config :kiln_cms, KilnCMS.CMS.SearchableFields, extractor: MyApp.SearchText
```

`MyApp.SearchText` implements `KilnCMS.CMS.SearchableFields.Extractor`:
`texts(definition, value)` returns a field's texts, or `:default` for the
generic reading above (`SearchableFields.default_texts/1` is public, for a
value the extractor decoded itself); the optional `order(definitions)`
orders the flagged fields — which matters, because the embedding model reads
only the first few hundred tokens of `search_text`. Use it when structured
values are stored as JSON text (common after a migration from another CMS),
to keep only some keys of a structured value, or to put identity fields
first. It runs inside every indexing write and every fire: a raise, throw or
exit falls back to the default for that field and is logged once per field;
an `order/1` result that drops, invents or repeats a definition is
corrected, so no field's text is lost or doubled.

## 8. Reranking  ·  Effort M–L · Risk M · *shipped (Bumblebee cross-encoder adapter, applied in hybrid/global when enabled)*

**Goal.** Reorder the top-k hybrid results with a stronger relevance model.

**Approach.** `KilnCMS.Search.Reranker` behaviour, optional `rerank: true` stage
in `hybrid/3` over the top ~20. Adapters: local cross-encoder via Bumblebee
(`bge-reranker-base`, another `Nx.Serving`), an LLM judge (Claude), or a hosted
rerank API. Gated like semantic search; off by default. Scoped 2026-09-04:
`KilnCMS.Ask`'s own `rerank` (`ASK_RERANK`) turns it on for `/api/ask` alone,
a bounded per-question cost — see `docs/rag.md`, "Reranking ask sources".

**Touches.** new `Search.Reranker` + adapter, `hybrid/3`, config, supervision.

## 9. Search analytics  ·  Effort M · Risk L · *shipped*

**Goal.** Learn what users search for — especially **zero-result** queries
(content gaps).

**Approach.** A privacy-first `KilnCMS.Analytics.SearchQuery` resource (query,
result_count, locale, timestamp; **no PII**, matching the existing page-view
analytics ethos). Record from the search entry points (user-initiated only, not
internal/backfill). Reports: top queries, zero-result queries, no-result rate.

**Touches.** `analytics.ex` + new resource + migration, recording hook in the
search facade, a dashboard panel.

## 10. Admin ⌘K global search  ·  Effort M · Risk L · *shipped*

**Goal.** Editor command palette to jump straight to content.

**Approach.** A LiveView modal + JS hook (`Cmd/Ctrl-K`) calling `:autocomplete`
(#4) across types (#7), grouped results, keyboard nav, navigate-to-edit.

**Touches.** an admin LiveComponent + hook, admin layout. Depends on #4, #7.

## 11. Ranking eval harness  ·  Effort M · Risk L · *shipped (`mix kiln.search.eval`)*

**Problem.** Every item above changed the ranking, and nothing measured it.
A deployment's search-ranking report (2026-09-04) traced a wrong
top citation to five mechanisms in this stack, each of which had passed a
green suite: the tests pin behaviours, not relevance. Its P8 asked for a
golden set and a task reporting recall@k and MRR per query class, run before
and after each change and wired into CI **as a report, not a gate**, until
baselines settle.

**What shipped.**

```bash
mix kiln.search.eval priv/search_eval/example.json          # this database, as /api/search reads
mix kiln.search.eval golden.json --ask                      # the order /api/ask cites sources in
mix kiln.search.eval golden.json --url https://example.com  # a live deployment, over HTTP
mix kiln.search.eval golden.json --json > after.json        # for diffing against before.json
mix kiln.search.eval golden.json --fail-below single_entity=0.9@5 --fail-below junk=1.0
mix kiln.search.eval golden.json --ef-search 200            # measurement-grade vector recall (or --exact)
```

The golden set is a JSON array of rows:

```json
[
  {"query": "pad thai", "expected": ["pad-thai"], "class": "single_entity", "type": "recipe"},
  {"query": "pad thai tom yum", "expected": ["pad-thai", "tom-yum"], "class": "multi_entity"},
  {"query": "stir-fried rice noodles with tamarind", "expected": ["pad-thai"], "class": "paraphrase"},
  {"query": "How is Pad Thai different from Tom Yum?", "expected": ["pad-thai", "tom-yum"], "class": "question_form"},
  {"query": "pad thia", "expected": ["pad-thai"], "class": "typo"},
  {"query": "asdfghjkl zzqqxx", "expected": [], "class": "junk"}
]
```

- `query` — what a user typed. `expected` — the slugs that should come back,
  in no particular order. `class` — one of `single_entity`, `multi_entity`,
  `paraphrase`, `question_form`, `typo`, `junk`, or an adversarial class:
  `cross_section`, `exact_phrase`, `prefix`, `joined_name`, `cjk_name` (see
  the adversarial fixture below). Optional `type` (a content
  type name or its section plural — ranks are then taken within that type)
  and `locale`.
- A **junk** row expects nothing and passes only when *nothing* is returned —
  the guarantee the semantic floor (#871) exists for.
- An object wrapping the array under `"rows"` or `"queries"` is accepted too,
  so a set exported from elsewhere needs no reshaping.

**What is measured.** Each query runs through `KilnCMS.Search.global/2` over
the content sections, read exactly as `GET /api/search` reads — `authorize?:
true`, no actor, so only published, world-readable content can score — and
the sections are sorted together by fused score, the cross-type order
`KilnCMS.Ask` selects sources in (and the only one the scores support: they
are comparable across sections because a sweep shares one `k` and one set of
leg weights). `--ask` judges `KilnCMS.Ask.answer/2`'s `sources` instead;
`--url` leaves the local database out of it and reads a deployment's
`/api/search` (or `/api/ask`) over HTTP, scoring the additive `score`/`legs`
fields those endpoints carry — which is what makes the eval possible against
the public API rather than the internals.

- **recall@k** (k = 1, 3, 5, 10; `--k 1,5,20` to change) — the share of a
  row's expected slugs ranked at or above k.
- **MRR** — the mean of 1 / (best rank any expected slug reached), 0 when
  none did.
- Class and overall figures are macro-averages over rows; junk rows count as
  1.0 / 0.0 in both.

The per-query block is the debugging value: each expected slug's rank (or
`missing`) and the **legs** that found it. "`tom-yum` missing" next to
"`thai-street-food` #1 keyword" is D3 (AND semantics) on one line; a hit found
by `fuzzy` alone on a query that named the title verbatim is D4.

**Exit status.** 0 whatever the numbers. `--fail-below CLASS=MIN[@K]`
(repeatable; `overall` allowed; K defaults to the largest `--k`) turns a
class's recall@K into a floor once a deployment has a baseline it wants to
hold. A threshold on a class with no rows, or a K not reported, fails rather
than passing silently.

**CI.** The main job runs the shipped example set after the suite —
`mix run priv/repo/seeds.exs` first, since the set is written against the
demo seeds — with `continue-on-error`, appends the table to the job summary
and uploads `search-eval.json` as an artifact. It never fails the build.

**Writing a golden set for your corpus.**

1. Take real queries: the search analytics (`KilnCMS.Analytics.SearchQuery`,
   the governance dashboard's zero-result list) already hold what people
   typed, and the zero-result ones are the rows most worth having.
2. For each, name the records that *should* answer it by slug — the last
   segment of their public URL — and classify it. Aim for a handful per
   class; five per class is thirty rows and enough to move a number when a
   ranking changes. Keep two or three junk rows: they are what stops a
   "fix" that widens recall by returning everything.
3. Put `type` on rows where only one content type is a fair answer (an
   ingredient query on a site whose recipes mention every ingredient), and
   `locale` on rows
   in a non-default locale.
4. Commit the file next to the deployment (a `projects/<name>/priv/` overlay
   is a fine home), run it with `--json` before touching the search config,
   again after, and diff. Run it with `--url` against production to measure
   what users actually get, not what the dev database ranks.
5. Only when the numbers have been stable across a few changes, add
   `--fail-below` for the classes you would want a PR to fail on.

**The adversarial fixture (A10).** Kiln's own gate is
`test/kiln_cms/search/ranking_fixture_test.exs`: a synthetic corpus seeded in
the test, and a golden set beside it
(`test/support/fixtures/search_ranking/adversarial.json`) built to trip the
ranking. It covers a section holding one weak match next to a large section
of strong ones (the #2175 lone-record effect), an exact phrase against its
words scattered through a ~10,000-word document, a query equal to one
record's Chinese name when another record's name contains it, a typo and a
junk query, a half-typed last word ("huang l" → "Huang Lian") and a name
typed without its space ("huangqi" → "Huang Qi"). It runs in the ordinary
test suite with a bag-of-words stub embedder, so the semantic, block and tag
legs take part. The file's `"gates"` (in `--fail-below` syntax) fail the
test. Its `"baselines"` record the classes the engine does not pass yet:
`cjk_name` and `joined_name`. A run that moves one prints a notice on the
pull request instead of failing, so the change carries its number. Raise
the baseline in the same pull request, or promote the class to a gate once
it passes. The table is appended to the job summary.

**Touches.** `KilnCMS.Search.Eval` (the pure metrics, unit-tested),
`KilnCMS.Search.Eval.Retriever` (the three sources), `Mix.Tasks.Kiln.Search.Eval`,
`priv/search_eval/example.json`, the CI step.

---

## Suggested phasing

- **A — Relevance core** (`#1` locale + `#5` weighting): shared stored weighted
  `search_vector`; fixes the i18n correctness gap and lifts ranking quality.
- **B — Results experience** (`#2` facets + `#3` highlighting).
- **C — Reach** (`#4` headless + autocomplete, `#6` typo tolerance).
- **D — Breadth & intelligence** (`#7` coverage, `#8` reranking).
- **E — Insight & UX** (`#9` analytics, `#10` ⌘K palette).

Dependencies: #1 & #5 share infrastructure (do together); #10 wants #4 + #7;
#2/#3 are independent enhancements to the existing actions. Start with **A** —
it's a correctness fix plus the biggest relevance win, and contained.
