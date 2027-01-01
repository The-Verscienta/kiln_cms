# GEO — Generative Engine Optimization

Structuring published content so LLMs and answer engines (ChatGPT, Perplexity,
Google AI Overviews) can discover and cite it accurately. The GEO analogue of
SEO ([issue #357](https://github.com/The-Verscienta/kiln_cms/issues/357)).

**Honest caveat:** GEO is an unsettled discipline. These features maximize
*citability* (structure, discoverability, clean surfaces); they do not guarantee
that any given engine cites you.

## Phase 1: `llms.txt`

Kiln serves **`GET /llms.txt`** — a Markdown index of published content following
the emerging [llmstxt.org](https://llmstxt.org) convention (the LLM analogue of
`sitemap.xml`). It lets answer engines find the site's canonical content in one
clean, structured file:

```markdown
# KilnCMS

> Published content from KilnCMS, indexed for language models (see https://llmstxt.org).

## Pages

- [Welcome to KilnCMS](https://example.com/welcome): A world-class, Elixir-native headless CMS.

## Posts

- [Hello, World](https://example.com/blog/hello-world)
```

Behaviour:

- **Published, default-locale records only.** Uses the same `authorize?: true`
  read and `KilnCMS.CMS.ContentTypes` discovery as the sitemap, so drafts and
  gated content never appear; dynamic types (D17) are included.
- **Grouped by content type** (Pages, Posts, and any custom type), with each
  entry's title, public URL, and `seo_description` when set.
- **Cached** under one aggregate key (`KilnCMS.Cache.llms_key/1`, 5-minute TTL),
  busted on every publish/unpublish and type change — exactly like the sitemap.
- **Bounded** to 10,000 entries so the per-request scan stays cheap.
- Served on the rate-limited `:probe` pipeline alongside `sitemap.xml` /
  `robots.txt`.
- AI crawlers (`GPTBot`, `ClaudeBot`, `PerplexityBot`, …) fetching the public
  pages themselves are rate-limited as their own class, at the browser limit by
  default; `llms.txt` and the `:probe` files are never charged by class. A site
  admin can lower the AI crawler share; see [bot-budgets.md](bot-budgets.md).
  To ask them to stay away, see [Keeping AI crawlers out](#keeping-ai-crawlers-out).

Implementation: `KilnCMSWeb.LlmsController`, route in `router.ex`, cache helpers
in `KilnCMS.Cache` (`llms_key/1`, `bust_llms/1`, per site).

## Keeping AI crawlers out

GEO works to be cited; some sites would rather their pages were not used at
all. Since #2469 a site admin can say so in the site's `/robots.txt`, at
**Configure → Outbound → robots.txt** (`/editor/robots-txt`), with two
switches:

- **Block AI training** disallows `/` for the crawlers that collect pages to
  train models: `GPTBot`, `ClaudeBot`, `anthropic-ai`, `Google-Extended`,
  `Applebot-Extended`, `CCBot`, `meta-externalagent` and `Bytespider`. The
  site stays in AI search answers.
- **Also block AI search and assistants** adds the AI search indexers and the
  fetchers an assistant sends when a person asks about a page: `OAI-SearchBot`,
  `ChatGPT-User`, `Claude-SearchBot`, `Claude-User`, `PerplexityBot`,
  `Perplexity-User`, `meta-externalfetcher`, `DuckAssistBot` and
  `MistralAI-User`. It turns the training switch on with it. This is the one
  that works against GEO: it takes the site out of those engines' answers too.

The lists are the release's, not stored per site, so a new AI crawler is
covered from the release that learns it. Step-by-step instructions, the rule
syntax and the order of the file are in
[Opt out of AI crawlers](seo.md#opt-out-of-ai-crawlers).

**`/llms.txt` still advertises the content.** The switches change only
`/robots.txt`; `/llms.txt`, the `?surface=llm` Markdown and the JSON-LD are
served as before, to anyone who asks. A crawler that obeys the file does not
fetch the site's pages, `/llms.txt` included, but the file stays public, and a
client that ignores robots.txt can read it. A site that turns on **Also block
AI search and assistants** while keeping `/llms.txt` is asking AI engines to
stay away and handing them an index at the same time; that is consistent only
if the index is for other readers.

**It is advice, not a block.** A crawler that ignores robots.txt still gets
every page, and the vendors say some user-triggered fetchers (`ChatGPT-User`,
`Perplexity-User`, `meta-externalfetcher`) may not follow it. To refuse an
address, use [Blocked addresses](ip-blocking.md); to limit what AI crawlers may
cost, lower **AI crawlers (%)** in [bot budgets](bot-budgets.md).

## The `:llm` surface (Phase 2, shipped)

Every document now fires a fourth surface, **`:llm`** — a clean, chunked
Markdown rendering (`KilnCMS.Firing.LlmMarkdown`): the title as `#`, heading
blocks as real `##…` headings, everything else as its plain-text projection,
blocks separated by blank lines so each is a naturally chunkable passage. A
block module may export an optional `to_markdown/1` for a richer rendering.

- Delivered raw as `text/markdown` at
  `GET /api/content/:type/:slug?surface=llm` (same immutable-artifact,
  cache-and-ETag path as the other surfaces).
- `llms.txt` links each entry's `([md](…?surface=llm))` form, per the
  llmstxt.org "markdown versions" convention.
- Included in static export (`llm.md`).
- **Deploy note:** content published before this feature has no `:llm`
  artifact until re-fired — run the re-fire sweep (below) for full coverage;
  the delivery route answers 503-retryable for a missing artifact as usual.

### Custom fields on the `:llm` surface

After the blocks, the `:llm` Markdown carries one `##` section for each custom
field an admin opted in with **Include in AI-readable outputs**
(`deliver_llm`): a text field as a paragraph, a group as one
`**Label:** text` line per text sub-field, and a flexible field as one `###`
heading per item followed by its lines. Nothing is added until a field is
opted in, so existing artifacts do not change. The same entries feed the
`:json_ld` `hasPart` below. A section is capped at 5,000 characters. Steps and
what is included are in
[Put custom field text in the AI-readable outputs](extending-content.md#put-custom-field-text-in-the-ai-readable-outputs);
the reasoning is [ADR 0082](decisions/0082-a-fields-text-reaches-the-llm-and-json-ld-artifacts-only-when-its-container-opts-in-with-deliver-llm.md).

## Expanded schema.org / JSON-LD (Phase 3, shipped)

The fired `:json_ld` surface goes well beyond the original bare `Article`:

**Per-type main node** (`KilnCMS.Firing.SchemaOrg`). Every content type
declares the schema.org `@type` of its document node — compiled types via the
Content macro (`use KilnCMS.CMS.Content, type: :page, schema_org_type:
"WebPage"`), dynamic types (D17) via the `schema_org_type` field on the type
definition (editable at `/editor/types`), so a documentation type can fire a
**`TechArticle`**. Values are allowlisted (`SchemaOrg.types/0`: the
`Article` family plus the `WebPage` family); unknown values fall back to
`Article`. A **`LiveBlogPosting`** (#2046) also carries `coverageStartTime`
/ `coverageEndTime` (from its first `datetime_range` field) and
`liveBlogUpdate`: the published, public records that reference it through
its type's first reverse field, newest first, capped
(`KilnCMS.Firing.LiveBlog`). The updates are found through their reference
edges, so one whose value was written without a save (raw SQL, a restored
backup) appears after its next save or after
[`mix kiln.links.backfill`](extending-content.md#rebuild-the-reference-edges-from-stored-values). Pages fire `WebPage`, posts `BlogPosting`. The node also carries
the citation-relevant metadata answer engines key on: `datePublished` /
`dateModified`, `inLanguage`, and the SEO description; Article-family types
carry the body as `articleBody`, the rest as `text`.

**Bylines** (#2044). A `:reference` field whose definition sets
`schema_org_property` (`:author` or `:contributor`) adds one `Person` per
readable target to the main node under that property, and a `ProfilePage`
names its person as `mainEntity` — see
[Author profiles and bylines](author-profiles.md).

**Opening hours.** A `:business_hours` field makes schema.org `Place` nodes at
the end of the graph; see
[Business hours fields](extending-content.md#business-hours-fields).

**Structured-data blocks.** Four first-party blocks whose `:json_ld` renders
expand the `@graph` (and which render meaningfully on *every* surface):

- **`faq`** — Q&A rows, fired as a **`FAQPage`** node (`Question` /
  `acceptedAnswer`). On `:llm` each question becomes a `###` heading with its
  answer as the following passage.
- **`how_to`** — ordered steps, fired as a **`HowTo`** node with positioned
  `HowToStep`s; a numbered list on `:llm`.
- **`claim`** — one sourced statement (citation / source metadata on claims,
  the per-claim counterpart of provenance
  [#340](https://github.com/The-Verscienta/kiln_cms/issues/340)): fired as a
  schema.org **`Claim`** node carrying its `citation`, or a **`ClaimReview`**
  (with `reviewRating`) when a fact-check rating is set. The citation rides
  the `:web` surface as a `<cite>` link and the `:llm` surface as a trailing
  `Source: [title](url)` line, so extracting engines pick up the source
  wherever they read.
- **`gallery`** — an ordered set of images, fired as one **`ImageGallery`** node
  holding an `ImageObject` per image with its alt as `name` and its caption as
  `caption` ([#482](https://github.com/The-Verscienta/kiln_cms/issues/482)). One
  node for the collection, not N loose images: that is the difference between
  "this page has several pictures" and "this page is a gallery", and it is why
  the block exists rather than a row of `image` blocks.

**And one block that deliberately fires nothing.** The **`accordion`** renders
the same `<details>/<summary>` panels as `faq` and contributes **no** node.

That is not an oversight, it is the reason it was added. `faq` always fires
`FAQPage`, so an editor reaching for "a thing that collapses" — a specification
table, a changelog, a set of terms — was publishing a claim that the page is a
list of questions and answers, which answer engines act on. The split is by
meaning, not by looks: use `faq` for genuine questions and answers, `accordion`
for everything else that folds.

Same deploy note as the `:llm` surface: content published before this feature
carries the old JSON-LD until re-fired.

## Opted-in custom fields on the `:json_ld` surface

The fired `:json_ld` main node carries `hasPart`, a list of schema.org
`WebPageElement`s (`name`, `text`), for the custom fields opted in with
**Include in AI-readable outputs**: one per text or group field, and one per
top-level item of a flexible field, named by its item type. At most 50
elements of 5,000 characters each. An Event-family type has none. Kiln's own
served pages keep their existing inline JSON-LD; this is a property of the
fired artifact. See
[Put custom field text in the AI-readable outputs](extending-content.md#put-custom-field-text-in-the-ai-readable-outputs)
and [ADR 0082](decisions/0082-a-fields-text-reaches-the-llm-and-json-ld-artifacts-only-when-its-container-opts-in-with-deliver-llm.md).

## Re-fire sweep

`KilnCMS.Firing.Sweep.run/0` enqueues one `FireWorker` per **published** Page /
Post / dynamic Entry (all locales, all orgs), refreshing every fired surface
through the normal `:firing` Oban queue — bounded concurrency, retries,
reference invalidation and search re-indexing included; editorial state,
versions and timestamps untouched. Run it once after any deploy that changes
what firing produces:

```bash
# dev / checkout
mix kiln.refire_all

# prod release — against the running node (Coolify → app container terminal)
/app/bin/kiln_cms rpc "KilnCMS.Firing.Sweep.run()"

# watch it drain (0 = done)
/app/bin/kiln_cms rpc "KilnCMS.Firing.Sweep.pending() |> IO.inspect()"
```
