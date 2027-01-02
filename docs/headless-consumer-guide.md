# Headless consumer guide

KilnCMS exposes content over **four** HTTP surfaces, and they deliberately return
**different JSON shapes**. This guide is a decision tree for picking the right one
and knowing what you'll get back. See also [api.md](api.md) (JSON:API + auth),
[headless-graphql-api.md](headless-graphql-api.md) (GraphQL), and
[json-api.md](json-api.md) (filtering reference).

Every Kiln site also serves a human-readable summary of these surfaces at
**`/developers`** (linked from the site header) — endpoints, auth in brief, and
the Swagger UI / OpenAPI spec links (#319).

**Building in Elixir?** Use the official client,
[`kiln_client`](https://github.com/The-Verscienta/kiln_cms/blob/main/clients/elixir/kiln_client/README.md)
— it wraps the JSON:API reads, search, and artifact surfaces with the safe
defaults below (published-only reads, `Req.Test`-stubbable) already encoded,
plus the [JSON:API writes](json-api.md#writing-330) (create, update, workflow
transitions, soft-delete — a `:read_write` key required) and a small `/gql`
helper.

**Building in JS/TS?** Use the official client,
[`@kiln-cms/client`](https://github.com/The-Verscienta/kiln_cms/blob/main/clients/js/README.md)
— the same surfaces and safe defaults as the Elixir client (published-only
reads, writes, GraphQL, injectable `fetch`), plus
preview tokens, `?as_of=` point-in-time reads, the `/api/sync` delta loop, and a bundled `kiln-types`
generator that emits per-site TypeScript types from `GET /api/schema` (dynamic
content types and custom fields included). `examples/astro-blog` consumes it
end to end.

**Building a native app?** [native-apps.md](native-apps.md) covers keeping a
phone's copy current: storing the sync cursor, backoff, iOS/Android background
refresh, ETags, `?fields=` for smaller payloads, webhooks as the push path,
and the change feed while the app is open.

## Try it live

The project's own site, [kilncms.dev](https://kilncms.dev), is a Kiln
instance, and its published content answers anonymous reads. The guides under
`/docs` are entries of a dynamic `doc` type, so you can try each surface below
with nothing installed:

```bash
# Filterable lists / metadata (JSON:API)
curl -g 'https://kilncms.dev/api/json/entries/published?filter[type_name]=doc&fields[entry]=slug,title&page[limit]=5' \
  -H 'accept: application/vnd.api+json'

# The rendered body of one document (the fired artifact)
curl 'https://kilncms.dev/api/content/doc/getting-started?surface=json'

# Hybrid search
curl 'https://kilncms.dev/api/search?q=migrations'

# What lives at this URL?
curl 'https://kilncms.dev/api/resolve?path=/docs/getting-started'

# Mirroring: the first page of a sync
curl 'https://kilncms.dev/api/sync?initial=true&limit=5'

# A typed query (GraphQL)
curl https://kilncms.dev/gql -H 'content-type: application/json' \
  -d '{"query":"{ publishedEntries(limit: 3) { count results { title slug } } }"}'
```

It is a documentation site, so it has no categories, tags or menus, and few
posts: those reads answer `200` with an empty list. It is read-only for you,
and the [rate limits](api.md#rate-limits) are a stock install's. The examples
in the rest of this guide use `localhost:4000` or `cms.example.com`, meaning a
site of your own.

## Decision tree

| You want… | Use | Returns |
|-----------|-----|---------|
| The **rendered body** of a published page/post (blocks, HTML, JSON-LD) | Artifact: `GET /api/content/:type/:slug?surface=json\|json_ld\|web` | Fired artifact — the immutable, pre-compiled output (Kiln v2 `_type` block model) |
| To **preview a specific draft** by share link (draft mode) | Mint: `POST /api/content/:type/:id/preview-token` (editor key, server side) — or an editor's **Copy preview link**. Redeem: `GET /preview/:token` | The draft's raw, editable block tree (curated public fields) — the working copy for a live document — behind a signed, read-only 15-minute token for that one document |
| To **mirror** the public site — a build cache, search index or edge store — and learn what was **taken down** | Sync: `GET /api/sync?initial=true`, then `?cursor=` | Upserts (with the fired artifact) and id-only deletes since your last cursor — see [api.md → Sync](api.md#sync-delta-api) |
| To **hear about changes as they happen** — refresh an open page, invalidate a cache, re-run a build step | Change feed: `GET /api/feed` (Server-Sent Events) | `published` / `updated` / `withdrawn` events with identifiers only, resumable by `Last-Event-ID` — see [Live updates](#live-updates-follow-the-change-feed) |
| **Filterable lists / metadata** (slug, title, SEO, dates, relationships), incl. drafts with a bearer token | JSON:API: `GET /api/json/...` | Resource attributes + relationship linkage. **No block body** (`blocks` is `public? false`) |
| **Taxonomy** (categories, tags) | JSON:API `/api/json/categories`,`/tags` **or** GraphQL `categories`,`tags` | Name, slug, description |
| **Search** (keyword, semantic, autocomplete) | JSON:API `/<type>/search`,`/semantic-search`,`/autocomplete` **or** GraphQL `search*`/`semanticSearch*`/`autocomplete*` | Matching records (metadata; no block body). Published-only **for anonymous callers** — with a bearer token, drafts match too. Delivery sites: use the `…/published` twins (`searchPublished*` etc.), which pin `state == :published` server-side (see "Drafts") |
| A **typed query** over published content by slug/locale | GraphQL `/gql` (`postBySlug`, `pageBySlug`, …) | Selected fields; no block body, author is the opaque `authorId` only |
| Whether a place is **open right now** | `GET /api/content/:type/:slug/open-now` (in the next client release also `kiln.openNow` / `KilnClient.open_now`) | `open`, `closed` or `unknown` for each set of business hours in the document, and when that changes — see [api.md → Open now](api.md#open-now) |
| An **image at a size, crop or format** the upload variants don't have | `GET /media/:id/t/:ops` via `kiln.imageUrl` / `KilnClient.image_url` | The image bytes, cached and immutable when version-pinned (see "Images") |

## Locales: what you get when a translation is missing

Every slug lookup — the artifact API, `/api/resolve`, JSON:API
`/<plural>/by-slug/:slug`, GraphQL `*BySlug`, and the built-in site — answers a
missing translation the same way: it walks the **site's fallback chain** for
the requested locale (`fr-CA → fr → en`, set at `/editor/locales`; a locale
with no chain falls back to the default locale) and serves the first published
variant. So:

- **Always read back which locale you got.** `x-kiln-locale` /
  `Content-Language` on HTTP responses, `locale` on the JSON:API resource and
  the GraphQL result, `locale` in `/api/resolve` and `/api/menus` bodies. On
  the built-in site's HTML pages read `x-kiln-locale` only: there
  `Content-Language` names the URL's language, which the page's chrome is in,
  not the served document's. A
  static build that generates `/fr-ca/…` pages should decide whether an
  English answer there is a page it wants (and whether it canonicalises to the
  English URL) — the API tells you, it does not decide for you.
- **Want exactly one locale?** Pass `fallback=false` (GraphQL
  `fallback: false`): you get that locale or a 404 / `null`. `fallback_locale=`
  replaces the chain with one locale.
- **A locale the site does not run is a `400 unsupported_locale`**, never a
  silent default — check `GET /api/locales`, which also publishes every
  locale's chain.
- **Navigation** follows a configured chain only, never the implicit hop to
  the default locale.

Details and the full parameter table: [api.md → Locale fallback](api.md#locale-fallback).

## Admin-defined (dynamic) content types

Types created in the admin UI (`/editor/types` — decision D17) are served
through the **same surfaces** as compiled types, with one difference: instead
of a typed schema per type, they share **one generic `entries` surface**,
scoped by the type's name:

| Surface | How |
|---------|-----|
| Artifact | `GET /api/content/<type name>/<slug>` — identical to compiled types; the `json` surface's `type` field is the dynamic type's name |
| JSON:API | `GET /api/json/entries?filter[type_name]=<name>` (+ `/entries/search`, `/semantic-search`, `/autocomplete` with `?query=…`, each with a published-only `…/published` twin) |
| GraphQL | `entryBySlug(slug, locale, typeDefinitionId)`, `searchEntries(query, filter: {typeName: {eq: "<name>"}})`, `entryTranslations`, `semanticSearchEntries`, `autocompleteEntries` (+ `searchPublishedEntries` / `semanticSearchPublishedEntries` / `autocompletePublishedEntries`) |
| Webhooks | Events are named by the dynamic type — `"<name>.published"` / `.updated` / `.unpublished` / `.archived` / `.deleted` / `.restored` / `.created` — exactly like compiled types |

Admin-defined **custom fields** are delivered in each entry's `custom_fields`
map on every surface — including the fired artifact's `json` surface — and are
**filterable/sortable** on the JSON:API and GraphQL list surfaces via
`custom_filter`/`custom_sort` (see
[json-api.md](json-api.md) → "Custom fields"), and through the typed
`custom_where` / `customWhere`. An operand of the wrong shape (an object, or
a list beside any operator but `in`) is a `400 invalid_argument` naming the
operator and the field, and a write that sends an object to a single field
is a `400` naming the field (the list cases are in json-api.md → "A single
custom field takes one value"). Scalar fields are JSON-native values; `media` and
`reference` fields are **write-time snapshots** — `{"id", "url", "alt"}` for
media, `{"id", "type", "slug", "title"}` for references, and an ordered
array of those for a media gallery or a list of references (a field defined
with `multiple: true`; `/api/schema` types it as an array) — so no extra
resolution is needed to render them (fetch fresh content by `id`/`type` when
you need more than the label). A reference field can accept only some records
(only published ones, say); `/api/schema` reports which as `x-kiln-selection`,
and a write that adds another is refused on the field with
`“Title” isn't one of the records this field accepts.` (see
[json-api.md](json-api.md) → "Writing a reference"). A `geolocation` field is
`{"lat", "lng"}` (plus optional `"zoom"`/`"label"`), and also appears on the
`json_ld` surface as the document's `contentLocation`. An `address` field is
one object, `{"country": "GB", "locality": "London", "postal_code": "SW1A 1AA",
…}`, with `country` always present and the other parts only when set. A
`business_hours` field is one object of `HH:MM` times by day,
`{"mon_opens": "09:00", "mon_closes": "17:00", …}`, with special dates and a
`time_zone` when they are set
([Business hours fields](extending-content.md#business-hours-fields)). To show
whether the place is open now, ask
[`GET /api/content/:type/:slug/open-now`](api.md#open-now) when the page is
shown, since an artifact is cached. A
`flexible` field is an ordered array of items of different kinds, each an
object with an `_id`, a `_type` naming its item type, that type's keys, and
`_settings` when it has settings: switch on `_type` to render each one, and
keep a `default` branch, because an admin can add item types at any time
(see [json-api.md](json-api.md#address-and-flexible-values)). None of these three can be
filtered on except for presence, or sorted. A single `reference` or `media`
field can be sorted on: by its target's current title (filename for media),
with targets the caller cannot read last. A `computed` field is
**derived server-side and read-only** — writing to its key is silently ignored,
and the artifact always carries a freshly recomputed value. Per-type typed
GraphQL/JSON:API schemas are deliberately not generated at runtime — promote
the type to a compiled one when you need them.

> **After an upgrade that changes a surface's shape**, a document last published
> before it keeps its old artifact until something reads it. The first read
> serves the old shape and enqueues a re-fire behind the request; reads in
> between are served from cache, so the new shape appears once that background
> job lands — usually seconds, longer if the firing queue is backed up (#615).
> Treat the transition as eventual, not next-request: **read
> `format_version` if you need to know which shape you have** rather than
> assuming the keys are present. An operator can migrate a whole corpus up front
> with `mix kiln.refire_all` instead of waiting for reads to drive it. Which
> changes move `format_version`, and which arrive without it, is
> [ADR 0060](decisions/0060-an-artifact-change-bumps-format-version-only-when-every-existing-document-needs-it.md).

## Word count and reading time

Every document exposes `word_count` (`wordCount` in GraphQL) and
`reading_time_minutes` (`readingTimeMinutes`) — folded from the block tree and
served wherever the rest of the document is, so you do not have to divide by
your own constant and get a different number from the editor's.

Reading time is `ceil(word_count / wpm)` at 230 words per minute by default,
configurable per deployment with `KILN_READING_TIME_WPM` (or `config :kiln_cms,
:reading_time_wpm` in a project overlay). The same rate drives the
`reading_time()` computed-field function, so a site using both gets one answer. Rounded
up, so any content at all is at least `1` and only genuinely empty content is
`0`.

> **Caveat.** One words-per-minute figure is an English-prose assumption.
> Scripts without spaces — Chinese, Japanese, Thai — are counted as words rather
> than characters, so their estimate is wrong in a way the calculation cannot
> see. Locale-aware rates are a follow-up.

## Why three different block shapes?

| Surface | Blocks field | Shape |
|---------|--------------|-------|
| Artifact `GET /api/content/:type/:slug` | ✅ `blocks` | Fired typed model (`{"_type": "...", ...}` per block), sanitized, ready to render |
| Preview `GET /preview/:token` | ✅ `blocks` | Raw editable blocks (what the editor holds), for a single draft |
| JSON:API / GraphQL | ❌ none | Block tree is **not** auto-exposed (`public? false`); these surfaces are for metadata, lists, search, and relationships |

A `rich_text` block's `body` in the artifact is Portable Text in the shape a
renderer expects. In a text block (a node whose `_type` is absent, `block` or
`code`) and its spans, `children`, `markDefs` and `marks` are lists,
`style`, `listItem`, `_key` and a span's `text` are strings, and `level` is
an integer; any of them may be absent or `null`. A body stored in another
shape, as the write API allowed before 1.13, is repaired when the document
fires: a string `marks` becomes a one-item list, a string child becomes a
span, and a node or child that isn't an object is dropped. An artifact
fired before 1.13 keeps the stored shape until the document fires again
([After a Kiln upgrade](#after-a-kiln-upgrade) covers how that reaches you).
If you send a body back as `block_tree`, send one from an artifact fired on
1.13 or later: an older one can be refused with a `400`
([json-api.md](json-api.md#block-tree-portable-text-check)).

**Rule of thumb:** render published bodies from the **artifact** surface (it has
CDN cache headers — `Cache-Control`/`ETag`/`Last-Modified`, see #188); use
**JSON:API/GraphQL** for discovery, lists, filtering, taxonomy, and search; use
**preview tokens** to share an unpublished draft. The artifact, JSON:API,
GraphQL `GET` and search surfaces are all CDN-cacheable when read anonymously —
see [Caching](#caching).

### Draft mode with a preview token

A front end's draft/preview mode needs one draft in a browser, and the browser
must not hold your API key. Mint on the server, redeem in the page:

1. Your server (holding an editor's `:read` key) calls
   `POST /api/content/:type/:id/preview-token` — or the editor pastes a link
   from **Copy preview link**, whose last path segment is the token.
2. Pass the returned `token` to the page (a cookie, a query param).
3. The page reads `GET /preview/:token` — no credential — until it expires 15
   minutes later; mint again on the next render.

To render the draft **in your own templates** (headless draft mode, #1887),
present the same token on the reads your published pages already make, as
`x-kiln-preview-token: <token>` (or `?preview_token=`):

- `GET /api/json/<type>/:id?include=content_links,incoming_links,tags` — the
  draft's record (a live document's working copy), with its edges to
  published documents. The id is the minting response's `id` (or
  `GET /preview/:token`'s);
- `GET /api/content/:type/:slug?surface=json|web|json_ld|llm` — the body,
  rendered live from the working copy in the published artifact's shape.

The token adds that one record to what the read returns; everything else is
answered as for an anonymous reader. Search, `by-slug` and the `/published`
twins stay published-only, GraphQL and `/mcp` ignore the token, writes never
read it, and a token that lapsed is a `404 invalid_preview` rather than the
published page.

See [api.md → Preview tokens](api.md#preview-tokens) for the response shape and
who may mint.

## Code blocks in rendered HTML

A code block with a line wider than your column scrolls sideways, and a
keyboard user can scroll it only if the block itself takes focus
([#2164](https://github.com/The-Verscienta/kiln_cms/issues/2164)). Kiln marks
up its code blocks for that on the `web` surface. On the `json` surface you
add the markup yourself.

### On the `web` surface

Every code block in a rich-text block carries `tabindex="0"`, `role="group"`
and an `aria-label`:

```bash
curl 'http://localhost:4000/api/content/page/install?surface=web'
```

```json
{
  "html": "<p>Run:</p><pre class=\"highlight\" tabindex=\"0\" role=\"group\" aria-label=\"Code sample\"><code class=\"language-elixir\">…</code></pre>"
}
```

- A block Kiln highlighted is `<pre class="highlight" …>`; one with no
  language, or a language Kiln has no highlighter for, is a plain
  `<pre tabindex="0" …>`.
- The label is translated into the document's locale: "Code sample",
  "Exemple de code" (`fr`), "Ejemplo de código" (`es`). It follows the
  document, not the request, so an English document served as a fallback for
  `?locale=fr` keeps "Code sample".
- Authors cannot set these attributes. The sanitizer strips them from stored
  HTML and Kiln adds them afterwards, so the values above are the only ones
  you will see.
- Code inside a plugin's own block is whatever the plugin renders, and may
  not carry them.

Kiln's stylesheet does not travel with the HTML, so **style the focus ring
yourself**. Without one, a keyboard reader can't see which block has focus.
Kiln's own pages use:

```css
pre[tabindex="0"]:focus-visible {
  outline: 2px solid var(--your-accent);
  outline-offset: -2px; /* inside the block, so an overflow: hidden parent can't trim it */
}
```

Pick a colour with 3:1 contrast against the code block's background (WCAG
1.4.11). Keep the attributes if you post-process the HTML: a sanitizer on
your side that drops `tabindex` or `aria-label` undoes this.

### On the `json` surface

The `json` surface is data, and its rich-text blocks are the stored prose
(a malformed Portable Text body repaired, see
[Why three different block shapes?](#why-three-different-block-shapes)): a
Portable Text block with `"style": "code"` in `body`, or sanitized
HTML in `legacy_html` (a plain `<pre>` or `<pre class="highlight">`, with no
`tabindex`). The guides at kilncms.dev `/docs` are stored as `legacy_html`.
If you render either one, add `tabindex="0"`, `role="group"` and a translated
`aria-label` to each `<pre>` and the focus ring above.

### After a Kiln upgrade

The attributes arrived in a release without a `format_version` change, so an
artifact fired before that release keeps its old markup until the document is
next published, edited or re-fired. A read does not re-fire it. An operator
re-fires every artifact at once after the upgrade
([Re-render published content after an upgrade](releasing.md#re-render-published-content-after-an-upgrade)).
What you see depends on how you cache:

- **You revalidate with `If-None-Match`** (a CDN, a browser, `URLCache`,
  OkHttp): you get the new markup on your next revalidation once the
  re-fire has run. A fired artifact's `ETag` is a digest of the body it
  serves, so it moves when the markup does
  ([#2463](https://github.com/The-Verscienta/kiln_cms/issues/2463)).
- **You keep a copy until a webhook says otherwise** (a static build, ISR, a
  mirror): you hear about it only if the operator ran the sweep with
  `notify: true` (`mix kiln.refire_all --notify`). Each document then
  arrives as `<type>.updated` with `"reason": "refire"` in `data` and an
  unchanged `updated_at`, so refetch it rather than drop it as a duplicate
  ([Webhooks](webhooks.md)). A silent sweep sends
  nothing; ask the operator which they ran.
- **You mirror with `/api/sync`**: nothing to do. A delta reports every
  re-fired document as an upsert with the new body, announced or not
  (#2584). Its `updated_at` is unchanged, so replace your copy rather than
  compare edit times. Expect the deltas after an upgrade sweep to carry most
  of the site.
- **You follow the change feed** (`GET /api/feed`): a sweep run with
  `--notify` sends an `updated` event per document with `"reason": "refire"`
  in `data`; refetch it as for an edit. A silent sweep sends nothing, and a
  resume after a dropped connection replays edits only, so a document that
  was only re-rendered while you were away is not replayed
  ([Change feed (SSE)](api.md#change-feed-sse)). Pair the feed with
  `/api/sync` if you must not miss one.

If you can't wait for the re-fire, add the attributes on your side as you
would for the `json` surface, skipping any `<pre>` that already has
`tabindex`.

## Tables in rendered HTML

A table wider than your column scrolls sideways inside its wrapper, and a
keyboard user can scroll it only if the wrapper takes focus
([#2464](https://github.com/The-Verscienta/kiln_cms/issues/2464)). It works
like [code blocks](#code-blocks-in-rendered-html): Kiln adds the markup on the
`web` surface, and on the `json` surface you add it yourself.

### Tables on the `web` surface

Every table in a rich-text block arrives inside a `div.kiln-table-wrap` that
carries `tabindex="0"`, `role="group"` and an `aria-label`:

```json
{
  "html": "<div class=\"kiln-table-wrap\" tabindex=\"0\" role=\"group\" aria-label=\"Scrollable table\"><table><tbody><tr><td>Flour</td></tr></tbody></table></div>"
}
```

- **A `legacy_html` table is wrapped too.** Before this, a table stored as
  HTML reached the `web` surface as a bare `<table>` with no wrapper. It now
  arrives in the same `div.kiln-table-wrap`. If your stylesheet targets
  tables as direct children (`.kiln-block > table`), switch to a descendant
  selector (`.kiln-block table`) or style `.kiln-table-wrap > table`.
- The label is translated into the document's locale, like the code-block
  label: "Scrollable table", "Tableau défilant" (`fr`), "Tabla desplazable"
  (`es`).
- Authors cannot set these attributes; the sanitizer strips them and Kiln
  adds them afterwards.
- A table nested inside another table's cell gets no wrapper of its own; it
  scrolls with the outer one.

Give the wrapper a horizontal scroll and a focus ring. Kiln's stylesheet does
not travel with the HTML. Kiln's own rules, minus its `.kiln-block` scope:

```css
.kiln-table-wrap {
  overflow-x: auto;
}
.kiln-table-wrap[tabindex="0"]:focus-visible {
  outline: 2px solid var(--your-accent);
  outline-offset: 2px; /* outside the wrapper, clear of the cell borders */
}
```

Pick a color with 3:1 contrast against the page background around the table
(WCAG 1.4.11). Keep the wrapper and its attributes if you post-process the
HTML.

### Tables on the `json` surface

The `json` surface carries the stored prose (a malformed Portable Text body
repaired): a Portable Text `"_type": "table"` block in `body`, or sanitized
HTML in `legacy_html`, where a
table is either bare or in a `div.kiln-table-wrap` with no other attributes.
If you render either one, put each top-level table in a scrolling wrapper with
`tabindex="0"`, `role="group"` and a translated `aria-label`, and add the
focus ring above.

An artifact fired before the release that added this keeps its old table
markup until it is re-fired; [After a Kiln upgrade](#after-a-kiln-upgrade)
covers how that reaches you. If you add the wrapper on your side meanwhile,
skip any `.kiln-table-wrap` that already has `tabindex`.

## Images: sizes, crops and formats on request

A `media_item` (JSON:API `/api/json/media-items`, GraphQL `featuredImage`)
carries `url`, `width`, `height`, `focal_x`, `focal_y` and a `variants` map of
the fixed renditions made at upload. For anything else — a 16:9 crop at 1080px,
a square thumbnail, AVIF — ask the transform endpoint:

```ts
import { createClient } from "@kiln-cms/client";

const kiln = createClient({ baseUrl: "https://cms.example.com" });

// <img src srcset sizes> for a 16:9 card, cropped around the editor's focal point
const src = kiln.imageUrl(media, { width: 1080, aspectRatio: "16:9", format: "auto" });
const srcset = kiln.imageSrcset(media, { aspectRatio: "16:9", format: "auto" });
```

What to know:

- **The builders need the media object, not just its id.** `v` (the version
  pin that makes a response cacheable for a year) is computed from `url` and
  the focal point, so pass the whole `media_item`. Without `url` the URL still
  works, with a five-minute lifetime.
- **A srcset takes `widths`, never `width`.** It sets each candidate's width
  itself, so `kiln.imageSrcset(media, { width: 800 })` throws
  `KilnArgumentError` and `KilnClient.image_srcset(media, width: 800)` raises
  `ArgumentError`, even when the value is `null`/`nil`. Earlier client
  versions dropped the option without a word. Pass the widths you want as
  `widths`.
- **Unsigned URLs snap.** From a browser the builders round `width`/`height`
  up to the server's size ladder, because the server only renders allowlisted
  sizes for unsigned URLs. Use `aspectRatio` rather than `height` for a fixed
  crop — snapping two sides independently changes the shape.
- **Signed URLs don't.** A server-side frontend holding the operator's
  `KILN_IMAGE_TRANSFORM_KEY` can sign (`kiln.signedImageUrl`,
  `KilnClient.image_url(media, sign_key: key)`) and ask for exact sizes. The
  key is a secret — never ship it to a browser bundle.
- **`format: "auto"`** returns the best format the browser accepts and sends
  `Vary: Accept`; behind a CDN that ignores `Vary`, pick explicit formats.
- **Visibility matches downloads.** A gated item's transforms are 404 for
  anyone who couldn't download it.

Full reference: [media-pipeline.md § On-the-fly transforms](media-pipeline.md#on-the-fly-transforms).

### Draft mode with a preview token

A front end's draft/preview mode needs one draft in a browser, and the browser
must not hold your API key. Mint on the server, redeem in the page:

1. Your server (holding an editor's `:read` key) calls
   `POST /api/content/:type/:id/preview-token` — or the editor pastes a link
   from **Copy preview link**, whose last path segment is the token.
2. Pass the returned `token` to the page (a cookie, a query param).
3. The page reads `GET /preview/:token` — no credential — until it expires 15
   minutes later; mint again on the next render.

See [api.md → Preview tokens](api.md#preview-tokens) for the response shape and
who may mint.

## Link previews: the `social` object

A front end that renders its own pages needs Open Graph and X (Twitter) card
tags that agree with Kiln's. The `json` surface carries the document's part of
them in `social` (#2258):

```bash
curl -s 'https://cms.example.com/api/content/post/hello-world?fields=social'
```

```json
{"id": "…", "type": "post",
 "social": {"title": "Hello, world",
            "description": "Our first post.",
            "image": "https://cms.example.com/uploads/hello.png"}}
```

| Key | Value |
|---|---|
| `title` | The effective SEO title (the author's, else the type's pattern), else the document's title. Always present; `null` only when the document has no title. |
| `description` | The effective SEO description. Absent when there is none. |
| `image` | The SEO image as an absolute URL. A site-relative image is put on the document's own site: its custom domain, else its subdomain, else `PUBLIC_BASE_URL` for the default site. Absent when there is none. |

These are the values Kiln's own pages use for `og:title` / `twitter:title`,
`og:description` / `twitter:description` and the page's own `og:image` /
`twitter:image` ([seo.md](seo.md#link-previews-open-graph-and-x-twitter-cards)).
`?fields=social` returns just this object, as above. Under an experiment
(`?variant_key=`), `title` at the top level is the variant's while
`social.title` stays the canonical one: a link preview is read by a machine,
and a variant never changes what a machine reads.

**What comes from the site.** `social` is per document, so it leaves out the
three values that belong to the site rather than the document: the card type,
`twitter:site` and the fallback image. Read the site's X username and default
image from `GET /api/site`, and apply Kiln's card-type rule yourself;
[Add the site-level tags](#add-the-site-level-tags) below walks through it.

Why these stay out of the artifact:
[ADR 0061](decisions/0061-site-level-values-stay-out-of-per-document-artifacts.md).

Not provided: `twitter:creator` and image alt text (`og:image:alt`).

**`image` is fixed when the document is fired.** It names the host the site
had at that moment. After a site's custom domain or slug, or the
deployment's `PUBLIC_BASE_URL`, changes, artifacts keep the old host until they
are re-fired (`mix kiln.refire_all`); Kiln's own pages resolve the host on
every request and are not affected.

**Older artifacts.** `social` arrived with `format_version` 4, so the schema
from `GET /api/schema` marks it optional, and an artifact fired by an earlier
release lacks it until it is re-fired. Kiln re-fires such an artifact in the
background after the first read that misses its cache; that read, and cached
reads for up to an hour after it, still get the old body. An operator can
re-fire everything at once with `mix kiln.refire_all`. After the re-fire, a
client or CDN that revalidates with `If-None-Match` gets the new body: the
artifact's `ETag` is a digest of the body served, so it moves with the re-fire
([#2463](https://github.com/The-Verscienta/kiln_cms/issues/2463)). Two kinds of
consumer can still keep the old body:

- **A copy kept until a webhook says otherwise** (a static build, ISR). The
  background re-fire sends no webhook, and neither does `mix kiln.refire_all`
  without `--notify`.
- **A cache that answers `If-Modified-Since` itself.** Kiln ignores
  `If-Modified-Since` and answers `304` only on `If-None-Match`. A cache
  between Kiln and your client that answers `If-Modified-Since` from the
  stored `Last-Modified` compares against the document's last edit, which a
  re-fire does not move. Its `304` renews the entry, so it keeps the old body
  until the document is next edited.

A `/api/sync` mirror needs nothing: the next delta sends each re-fired
document again (#2584).

Read `social` as optional and fall back to `title` when it is missing. Why
`social` moved `format_version` when other new keys didn't:
[ADR 0060](decisions/0060-an-artifact-change-bumps-format-version-only-when-every-existing-document-needs-it.md).

### Add the site-level tags

You start with a front end that writes its tags from `social`, as above. At the
end, its cards carry the site's X username and fall back to the site's default
image, as Kiln's own pages do. No credential is needed, and none should be
sent (see Caching below).

1. **Fetch the site's values.** Request `GET /api/site` on the host of the
   site you render: it answers for the site the host names, like every
   delivery surface.

   ```bash
   curl -s https://cms.example.com/api/site
   ```

   ```json
   {"site_name": "Acme Docs",
    "twitter_site": "@acme",
    "social_image_url": "https://cms.example.com/uploads/card.png"}
   ```

   Every key is always present; the two that can be empty are `null`.

   | Key | Value |
   |---|---|
   | `site_name` | The site's name, as its pages' `<title>` carries it: Branding's **Site name**, else the operator's `SITE_NAME`, else `KilnCMS`. Never `null`. A site nobody has branded therefore answers the deployment's default name, not one of its own. |
   | `twitter_site` | Branding's **X (Twitter) username** as `@handle` (a saved `acme` comes back as `@acme`), or `null`. Per site only; there is no instance-wide default. |
   | `social_image_url` | Branding's **Default social image** as an absolute URL, or `null`. A site-relative image is put on the site's own host (custom domain, else subdomain, else `PUBLIC_BASE_URL`); a full `https://` URL is passed through. |

2. **Combine it with each document's `social`.** These are Kiln's own rules
   ([seo.md](seo.md#link-previews-open-graph-and-x-twitter-cards)):

   - `og:image` / `twitter:image`: `social.image ?? site.social_image_url`.
   - `twitter:card`: `summary_large_image` when either image is present, else
     `summary`. This rule is the one part that stays with you; no endpoint
     answers it.
   - `twitter:site`: `site.twitter_site`; leave the tag out when it is `null`.
   - `og:title` / `twitter:title`: `social.title`, else `site.site_name`.

   ```ts
   const site = await fetch("https://cms.example.com/api/site").then((r) => r.json());

   function socialTags(social) {
     const image = social?.image ?? site.social_image_url;

     return {
       "og:title": social?.title ?? site.site_name,
       "og:description": social?.description,
       "og:image": image,
       "twitter:card": image ? "summary_large_image" : "summary",
       "twitter:site": site.twitter_site,
       "twitter:title": social?.title ?? site.site_name,
       "twitter:description": social?.description,
       "twitter:image": image,
     };
   }
   ```

   Render only the entries with a value, so no tag goes out with
   `content=""`.

3. **Check a page.** For a document with no image of its own, your
   `og:image` should now equal `social_image_url`, and your `twitter:site`
   the one on the same page rendered by Kiln.

Fetch `/api/site` once per build or render, not once per document: the
values are the site's, the same for every page.

**Caching.** An anonymous response is shared-cacheable like search:
`public, max-age=60, stale-while-revalidate=60`, a weak `ETag` that answers
`304` to `If-None-Match`, and `Vary: Accept, Authorization, Origin`. A valid
API key or bearer token gets the same body as `private, no-store`, so leave
credentials off this request. With `KILN_CDN_PURGE_URL` set, a Branding save
that changes one of the three values purges the site's CDN key, so the new
value is served at once, and so does a change to the site's custom domain or
slug, which moves the host of a site-relative default image (#3194). Without
a purge, those changes show within the `max-age` plus
`stale-while-revalidate` (two minutes by default), and so does an operator
changing `SITE_NAME` or the branding config, which never purges. A static build sees a Branding change only when
it next runs; a Branding save sends no webhook.

What can go wrong:

- **`401`.** The request carried an `Authorization` header with an invalid
  key or token. A bad credential is refused even where none is needed: drop
  the header.
- **`404`.** The host names no Kiln site, and the deployment refuses unknown
  hosts (always, once it has more than one site). Request the site's own
  host. On a one-site deployment, which doesn't refuse them by default, an
  unknown host gets the default site's values instead.
- **`503` with `"code": "temporarily_unavailable"`.** The site's Branding
  settings could not be read. Retry after the `Retry-After` delay (2 seconds).
  The response is never cached, and Kiln sends it rather than its stock
  defaults so a cache never keeps a branded site's previews under Kiln's name.
- **`site_name` is `KilnCMS`.** Nobody has set a site name in Branding and the
  operator has not set `SITE_NAME`. A site admin sets one at
  **Delivery → Branding** (`/editor/branding`).

## Tell how recent an artifact is

The `json` artifact carries `updated_at`: when its document was last written,
in the same ISO 8601 form as the webhook payload's `data.updated_at`
([#3951](https://github.com/The-Verscienta/kiln_cms/issues/3951)). Use
it to check that the body you fetched already includes the edit a webhook told
you about. Kiln sends the webhook without waiting for the artifact to be
fired, so a fetch made straight away can still get the previous body.

1. **Keep two values from the webhook:** `data.id` and `data.updated_at`.
2. **Fetch the document's `json` artifact.** `?fields=updated_at` is enough to
   look at the key on its own:

   ```bash
   curl -s 'https://cms.example.com/api/content/post/hello-world?fields=updated_at'
   ```

   ```json
   {"id": "…", "type": "post", "updated_at": "2026-12-19T17:17:27.123456Z"}
   ```

3. **Compare with "at or after", never equality:**

   ```js
   function includesEdit(artifact, event) {
     return (
       artifact.id === event.data.id &&
       artifact.updated_at !== undefined &&
       new Date(artifact.updated_at) >= new Date(event.data.updated_at)
     );
   }
   ```

   `true` means the body was fired from that edit or a later write. On
   `false`, fetch again after a few seconds, and stop after a few tries. A
   CDN in front of Kiln can also answer with an older copy (artifacts are
   sent with `max-age=300`). A different `id` means the slug answered with
   another document, such as a locale fallback.

If your page states which version it shows, copy the value from the artifact
you rendered. Don't take it from the webhook, or from the `updated_at` that
`/api/sync` puts beside the artifact: those describe the document, and the body
you hold may be older. Put it in a `kiln-revision` meta tag and Kiln can check,
after each change, that your page shows it
([Add the marker to your pages](webhooks.md#add-the-marker-to-your-pages)).

**What it does not tell you.** It is a last-write time, not a content
revision:

- **It can be later than the last webhook's value.** Some writes send no
  webhook but still move it, such as an editor saving a working copy of a live
  page.
- **It can move while the content stays the same.** Marking a page reviewed is
  a write; the next time the document is fired, the artifact carries the new
  time.
- **The body can change while it stays the same.** An edit to an embedded
  fragment, a computed field that depends on today's date or a changed setting
  re-fires the document without writing it. Use the `ETag` to detect a changed
  body ([Caching](#caching)).

**When it is absent.** Treat a missing `updated_at` as "unknown", not as old:

- a point-in-time read (`?as_of=`) never has it, because version history does
  not record it;
- an artifact fired before `format_version` 5 lacks it until it is re-fired,
  which happens in the background after the document is first read on the new
  release, or when an operator runs `mix kiln.refire_all`.

## Author / PII

No surface exposes author email or role. Content carries only the opaque
`authorId` (JSON:API/GraphQL) and the display `name` is used server-side for the
JSON-LD/byline. See [headless-graphql-api.md](headless-graphql-api.md) → "Author
PII".

## Drafts

`*BySlug` GraphQL queries always return published content only (the action
hard-filters `state == :published`). To read a known draft, use a bearer token
with JSON:API `filter[state]=draft` or a `/preview/:token` link. See
[api.md](api.md) → "Reading drafts".

### Delivery sites: an API key widens what you see

The read policy authorizes **any editor/admin identity for every workflow
state** — and that includes a service API key attached as a bearer token. A
public frontend that sets its key "for rate limits" or "as a service identity"
is *not* an anonymous caller: its plain-index reads (`GET /api/json/<plural>`)
and **all search routes** silently include drafts. With an **admin** key it is
worse than drafts — the admin policy bypass skips the audience and passphrase
checks too, so the base routes also return audience-gated and passphrase-locked
bodies (#1013).

Two independent defenses; use both:

* **Mint delivery keys on a `:viewer` account** (see [api.md](api.md) → "API
  keys"). A viewer identity only ever matches published content, so the key
  *cannot* widen visibility no matter which route it hits.
* **Read the published-only surfaces anyway.** For lists/detail, use
  `GET /api/json/<plural>/published` (the `:published` action filters
  `state == :published` server-side; see [json-api.md](json-api.md) → route
  table) rather than the plain index. Search has the same twins (#297):
  `/search/published`, `/semantic-search/published` and
  `/autocomplete/published` (GraphQL: `searchPublished*`,
  `semanticSearchPublished*`, `autocompletePublished*`) pin, server-side,
  exactly what an anonymous visitor could read — published, `audience: :public`,
  and no passphrase (#1013) — with the same query surface minus the `state`
  facet, so the filter cannot be widened by any credential. Prefer these over
  remembering to pass `state=published` on every call to the base routes.

Treat "what can this credential see" as part of its blast radius: a leaked
editor-keyed delivery config exposes drafts, and an admin-keyed one exposes
every paying member's content as well — not just rate-limit headroom.

### A bad bearer token is a `401`

A malformed, expired or foreign JWT in `Authorization: Bearer …` is answered
`401` with an `invalid_token` error envelope and
`WWW-Authenticate: Bearer error="invalid_token"`, on `/api/json` and the other
`/api` routes. On `/gql` the body is GraphQL-shaped:
`{"errors":[{"message":…,"code":"invalid_token","extensions":{"code":"unauthenticated"}}]}`.
The response is `Cache-Control: private, no-store` with `Vary: Authorization`.
The scheme is case-insensitive: `Bearer`, `bearer` and `BEARER` are the same,
for a JWT and an API key (`kiln_…`) alike (#2632). A bare `Bearer` with no
token is refused in any case. A bad token used to be served as anonymous, so a
client with a stale token read public content and took it for success; treat this `401` as
"re-authenticate", not as "forbidden". A request with no `Authorization` header
is still anonymous, and a bad `kiln_` key was always a `401`.

The GraphQL WebSocket `/ws/gql` follows the same rule at connect (#2634): a
`token` connection param that does not verify is refused, and the handshake
answers `403`, where it used to connect as anonymous. That includes a `kiln_`
API key, which that socket never accepted: use `POST /gql` with a key. An
`authorization` connect param is read under the scheme in any case, so
`bearer <garbage>` and a bare `Bearer` are refused the same way (#2632).
Connect with no `token` or `authorization` param to read as the public.
A socket that did connect with a token lives no longer than that token: it is
closed when the token is signed out, and within about 30 seconds of the token
expiring or being revoked, and a document sent on it after that is answered
with `extensions.code: "unauthenticated"`. Sign in again and reconnect
([Connecting with a token](headless-graphql-api.md#connecting-with-a-token)).

The visual-editing bridge socket `/ws/bridge` refuses an `api_key` that does
not authenticate in the same way (#2870): a `kiln_` key that is unknown,
revoked or expired always, any other value unless the escape hatch below is
set. A front end holding a dead key loses live updates on published documents
too ([the bridge protocol](visual-editing-bridge.md#the-protocol-for-other-clients)).

A `403` with `code` (or `extensions.code`) `second_factor_required` is a
different answer: the token is valid, but the site now requires its account to
set up two-step sign-in. See
[Accounts a site requires two-step sign-in of](api.md#accounts-a-site-requires-two-step-sign-in-of).

An operator who needs time to fix a client can set
`KILN_API_REJECT_INVALID_BEARER=false` to restore the anonymous fallback, over
HTTP, on `/ws/gql` and, for a value that is not a `kiln_` key, on
`/ws/bridge`. That escape hatch is kept for one more release
and then removed, once the stale-token count it watches is zero
([ADR 0017](decisions/0017-an-unverifiable-bearer-flips-on-a-minor-with-a-breaking-note-and-is-counted-first.md),
[ADR 0012](decisions/0012-headless-services-get-a-draft-write-api-key-scope-not-oidc-pass-through.md)).

### Help someone back in from your own sign-in screen

A front end that signs members in with `POST /api/auth/sign_in` should be
ready for a `401` `challenge_required`: the operator can ask that endpoint
for a human-verification check with `CHALLENGE_API_SIGN_IN`, and a later
release asks it by default wherever a provider is configured (2.0.0, not
before 2027-06-17). Draw the widget from the error's `meta` and send the request
again with `challenge_token`
([Human verification](api.md#human-verification)).

It can also
offer "Forgot your password?", "Email me a sign-in link" and "Paused after
too many attempts?" without sending people to Kiln's own pages (#2511). Post
the address and a `kind` to `POST /api/auth/recovery` on the site's own host:

```bash
curl -s -X POST https://docs.example.com/api/auth/recovery \
  -H 'content-type: application/json' \
  -d '{"email": "member@example.com", "kind": "sign_in_unlock"}'
# 202 {"status": "accepted"}
```

`kind` is `password_reset`, `magic_link` or `sign_in_unlock`. The answer is
`202` for every address, so show the same "if there is an account, we've
emailed it" message whatever happens. The link in the email opens in a
browser; there is no API route that redeems it or turns it into a token, so
the person signs in to your app again afterwards. The request counts against
the per-IP sign-in limit (40 a minute), and bad input is a `422`
(`missing_parameters` or `invalid_kind`). Which kinds mail whom, and every
error: [Start an account recovery from your app](api.md#start-an-account-recovery-from-your-app).

## Mirroring: sync instead of re-reading everything

A static build or search index that polls JSON:API with
`filter[updated_at][gt]=<last run>` picks up new and edited documents, but
never a removal: an unpublished, archived, deleted, locked or members-only
document just stops matching. It stays in your mirror indefinitely — and for a
document someone *locked* or moved behind a paywall, that is a leak.

`GET /api/sync` is built for this ([api.md → Sync](api.md#sync-delta-api)).
Run `?initial=true` once, follow `cursor` while `has_more`, store the final
cursor, and poll with it; every `delete` is a document to drop. In JS:

```ts
const { items, cursor } = await kiln.sync({ cursor: await load() });
for (const item of items) {
  if (item.op === "upsert") await mirror.put(item.id, item.artifact);
  else await mirror.remove(item.id);
}
await save(cursor);
```

What sync reports is the **anonymous** view whatever key you configure, so it
is safe to point a delivery key at it — and a delete never says why a document
left, or names one you were never sent.

**A document that is still compiling arrives one request later.** A page can
answer `200` with a `pending` list beside `items`: public documents with no
fired artifact yet, such as one published a moment ago. You don't have to do
anything with it. The cursor you store carries them, and a later request with
that cursor sends each one as an ordinary upsert once it has fired, or as a
delete if it stopped being public meanwhile. Poll again after a few seconds if
you want them sooner. Only a page with more compiling documents than a cursor
can carry (25) answers `503 artifact_compiling`: retry the same cursor after
`Retry-After`, and don't restart from `initial=true` because of it.
`kiln.sync()` retries a `503` three times, 2 seconds apart, by default
(options `retries` and `retryDelayMs`). It returns `items` and `cursor` only.
To look at `pending` yourself, read pages with `kiln.syncPage()`: the field is
in each page's body, though its `SyncPage` type doesn't declare it yet. The
full rules are in [api.md → Sync](api.md#sync-delta-api).

For an app on a phone, see [native-apps.md](native-apps.md#mirroring-with-sync)
for where to keep the cursor and when (not) to start over.

## Live updates: follow the change feed

`GET /api/feed` pushes an event the moment a public document is published,
updated or withdrawn, over [Server-Sent Events](https://developer.mozilla.org/en-US/docs/Web/API/EventSource),
so an open page or a cache can react without polling. It shows what an
anonymous reader may learn, whatever key you use, and it carries identifiers,
never content: you fetch the document the way you already do. The reference
(every event, every refusal, the limits) is
[api.md → Change feed (SSE)](api.md#change-feed-sse).

You start with a Kiln site serving published, public content and a front end
that already reads it through `/api/content` or `/api/sync`. At the end, the
front end updates itself when an editor publishes, and catches up on what it
missed after a dropped connection.

1. **If the front end runs in a browser on another origin, allow that
   origin.** An operator adds it to `CORS_ORIGINS` (for example
   `CORS_ORIGINS=https://www.example.com`) and restarts. A front end served
   from the Kiln host itself, or a server-side consumer, skips this step.
2. **Open the stream by hand to see what it sends.**

   ```bash
   curl -N -H 'Accept: text/event-stream' 'https://cms.example.com/api/feed?type=post'
   ```

   The connection stays open. You see `retry: 3000`, then an `event: ready`
   with an `id:` and `data: {"resumed":false}`. Every 25 seconds a `: ping`
   line follows. Leave out `?type=` to hear every content type.
3. **Publish a post** in the editor, or through the API. The open `curl`
   prints:

   ```text
   event: published
   id: SFMyNTY…
   data: {"affected":[],"id":"6f1c…","locale":"en","published_at":"2026-11-10T09:30:00Z","slug":"hello","type":"post"}
   ```

   Unpublish it, and an `event: withdrawn` with only `type` and `id`
   follows. A members-only or locked post publishes nothing on the stream.
4. **Subscribe in the front end.** `EventSource` reconnects on its own after
   a drop, sending the last `id:` it saw as `Last-Event-ID`, and the server
   replays what the client missed before going live again:

   ```ts
   const KILN = "https://cms.example.com";
   const saved = localStorage.getItem("kiln-feed-id");
   const url = new URL("/api/feed", KILN);
   url.searchParams.set("type", "post");
   // EventSource cannot set headers, so a resume after a page load goes in
   // the query string; later reconnects send Last-Event-ID themselves.
   if (saved) url.searchParams.set("last_event_id", saved);

   const feed = new EventSource(url);
   const remember = (e: MessageEvent) => {
     if (e.lastEventId) localStorage.setItem("kiln-feed-id", e.lastEventId);
   };

   for (const kind of ["published", "updated"]) {
     feed.addEventListener(kind, async (e) => {
       const { type, slug, locale } = JSON.parse(e.data);
       const res = await fetch(`${KILN}/api/content/${type}/${slug}?locale=${locale}`);
       if (res.ok) render(await res.json());
       remember(e);
     });
   }

   feed.addEventListener("withdrawn", (e) => {
     const { id } = JSON.parse(e.data);
     removeById(id); // a withdrawal names the id only, never the slug
     remember(e);
   });

   feed.addEventListener("ready", remember);

   feed.addEventListener("reset", async (e) => {
     // The saved id is too old, or not valid: rebuild from a full sync.
     // The stream itself stays open and live.
     await resyncFrom(`${KILN}/api/sync?initial=true&type=post`);
     remember(e);
   });
   ```

   After a reconnect you see the missed events, then `ready` with
   `{"resumed":true}`. Key your copy by `id`: a `withdrawn` event carries no
   slug.
5. **Make every handler safe to run twice.** The same event can arrive twice
   (a resume starts 10 seconds before the id it was given, and live events
   that arrive during the replay can repeat it). Refetching a document twice,
   or removing an id you no longer hold, is harmless.

You can switch transports at any point: every `id:` is also a
`GET /api/sync?cursor=` cursor, so a build that only runs now and then can
store the last id a long-running process saw and fetch the changes, with
bodies, from sync.

**What can go wrong.**

* **`event: busy`, then the connection closes.** The server refused the
  stream for now; `data` says why (`rate_limited`, `too_many_streams`,
  `node_full`, `replay_busy` or `shutting_down`). It also sent a `retry:`, and
  `EventSource` reconnects after it on its own. Do nothing. If it is
  `too_many_streams`, open fewer streams per visitor: 50 per client address
  (or per API key) is the cap, and visitors behind one NAT share an address.
* **`event: shutdown`.** A deploy is stopping that server. `EventSource`
  reconnects, with its last id, to whichever server answers next.
* **`event: reset` with `invalid_cursor`.** The id was altered, belongs to
  another site, or was signed before the server's `SECRET_KEY_BASE` was
  rotated. With `too_far_behind`: the id is more than 24 hours old, or more
  than 1,000 events have happened since. Re-sync with `/api/sync?initial=true`
  as in step 4.
* **The stream stops for good** (`EventSource.readyState` is `CLOSED`). The
  server answered something other than `200`: a `429` (over the `api` rate
  limit, which every connect is charged to), a `401` (a bad API key or bearer
  token) or a `404` (the `type` does not exist, or no longer does). A native
  `EventSource` never retries these; open a new one when the cause is fixed.
* **The fetched document is the old version.** A CDN in front of Kiln can
  serve `/api/content` from its cache for up to its `max-age` (300 s for an
  artifact) unless the operator set `KILN_CDN_PURGE_URL`
  ([Caching](#caching)). Fetching through `/api/sync` with the event's id
  is never cached.
* **Nothing arrives behind a proxy.** A proxy that buffers responses holds
  the events back. Kiln sends `x-accel-buffering: no` for nginx; other
  proxies need buffering turned off for `/api/feed`, and an idle timeout
  above 25 seconds.

## Submitting drafts from your app: the `draft_write` key

If your app needs to **send content to Kiln for a human to review** (a
user-submitted article, an imported listing), give its service a
`draft_write` API key rather than a `read_write` one. It can create content and
edit **its own drafts** and nothing else, whatever the account behind it can do
([ADR 0012](decisions/0012-headless-services-get-a-draft-write-api-key-scope-not-oidc-pass-through.md)).

* **Minting is admin-only**, at `/editor/api-keys`. Pick the `draft_write`
  access; the key must expire within `:draft_write_key_max_ttl_days` (default
  30 days), and its owner must be a viewer-tier service account, not an editor
  or admin. An admin can also give it a **self-rotation window** (below), so
  the service renews it without a person re-minting it every month.
* **It may:** `create` (JSON:API `POST`, GraphQL `create…`, `/mcp` `create_*`),
  and `update`/autosave a document that is still a **draft** and that the key's
  account **authored**. Nothing in review, archived or live.
* **It may not:** publish, unpublish, schedule, archive, delete, submit for
  review (a person moves a draft into the queue), restore a version, edit a
  live document or someone else's draft, or touch media. Each is refused
  (`403`; a row it may not read is a `404`).
* **Drafts cannot set tags, a category or related links.** Those links are
  separate writes the key is refused, so a human files the draft when they
  review it. Custom fields, blocks, title and the like are fine.
* **It neither sees nor writes private custom fields.** A value sent for one is
  refused as an unknown field is, *"notes" is not a defined custom field*; a
  value an editor filled in, or a default, stays stored and is not in the
  response. A required private field isn't asked of the key: the first editor's
  save asks for it.
* **It can send back the `custom_fields` it read.** A reference to a document
  the key can't read is missing from what it was served, and stays stored. In a
  field that holds a list of items, send every item with its `_id` and give a
  new item a new UUID. Without them Kiln may not be able to tell which item was
  which, and refuses the write: *has items that can't be matched to the stored
  ones — send each item with its _id*.
* **The body is checked.** Portable Text in `block_tree` that a reader would
  have to repair (a `marks` that is a string, `children` that aren't
  objects, …) is refused with a `400` naming the path, and nothing is
  written ([json-api.md](json-api.md#block-tree-portable-text-check)).
  `body_markdown` is converted on the server and never meets this check.
* **Media is refused** on every route: `/api/media*`, the media `PATCH` and
  GraphQL `updateMediaItem`. Upload through a `read_write` key on an editor
  account, or ask an editor to attach images.
* **It reads as its account does:** published content (audience permitting)
  plus the drafts it authored. It cannot read other authors' unpublished
  content and has no revision history.

### Keeping the key alive: self-rotation

If the admin minted the key with a self-rotation window ("Self-rotation" at
`/editor/api-keys`; up to a year), the service can exchange it for a fresh one
before it expires:

```bash
curl -X POST https://kiln.example.com/api/keys/rotate \
  -H "Authorization: Bearer $KILN_DRAFT_KEY"
```

```json
{"data": {"id": "…", "api_key": "kiln_…", "expires_at": "2026-12-06T…",
          "rotatable_until": "2027-05-05T…", "rotated_from_id": "…"}}
```

* The new key has the same account, scope and name. It expires 30 days out
  (`:draft_write_key_max_ttl_days`), or at `rotatable_until` if that is sooner.
  After `rotatable_until`, ask an admin for a new key.
* **The old key is revoked the moment this answers.** Write the new key to
  your secret store first, then switch to it. Workers still using the old key
  get `401` until they reload; that is expected.
* **Rotate from one place**, on a schedule (for example when fewer than 7 days
  are left), not from every worker on a 401.
* **Never present a rotated-away key to this endpoint again.** Kiln reads that
  as a stolen key: more than 120 seconds after the rotation it revokes the
  whole chain, including your current key, and alerts the platform admins. That
  holds wherever the old key is sent from, also outside the networks it was
  [bound to](api.md#api-keys-third-party-access). If you lose
  the `201` (a network failure mid-request), do not retry with the old key;
  ask an admin to mint a new one.
* `401` (`invalid_api_key`): no key, or it is revoked/expired, or its scope
  is one this Kiln release doesn't know (a key minted by a newer release,
  met after a rollback; ask an admin to mint a new one). `403`
  (`forbidden`): not a drafts-only key, or it has no rotation window or the
  window has closed. `409` (`not_rotatable`): it was rotated by a concurrent
  request, or its account was given an editor or admin role. `500`: a server
  failure; the old key still works, so retry later. This endpoint
  never treats a request as anonymous, with or without
  `KILN_API_REJECT_INVALID_BEARER`.
* The scheme may be in any case (`bearer kiln_…` works), and the key need not
  be the first `Authorization` value, so a proxy that adds its own doesn't
  break rotation; if there is more than one key, the first decides (#2632).

### Telling reviewers who it was for: `X-Kiln-On-Behalf-Of`

Send `X-Kiln-On-Behalf-Of: <your user id>` on the **create** (`POST`) and Kiln
stores it on the draft, with the key's id and name, so a reviewer can see
"submitted by Verscienta for user 42". It is an opaque label of your choosing,
trimmed of control characters and capped in length. It is **stored only, never
authorization**: Kiln does not check it, trust it or act on it, and sending it
with any other key is ignored. These **provenance fields**
(`created_via_key_id`, `created_via_key_name`, `on_behalf_of`) are readable on
JSON:API, GraphQL and `/mcp` by **authenticated callers only**: an editor or
admin, and your own `draft_write` key for the drafts *it* created (not another
key's). Anonymous callers, preview-link holders and viewer-tier accounts never
get them, on a published row or a draft: the label may identify an end user
and a published document is world-readable. For them the field is **absent**
from a JSON:API `attributes` object (also with `?fields[post]=on_behalf_of`),
and `null` in GraphQL, where a query that selects the field also receives a
`forbidden_field` entry in `errors` beside the data. They are deliberately not
in webhook payloads, the preview endpoint or `/api/sync`. They show in the
editor, read from the draft itself; they are **not** recorded in version
history, whose read scope (every draft of the key's owner) is wider than theirs
(the drafts this key created).

## Editorial tooling: version history and releases

Two editor-tier reads exist for tools *about* the content rather than sites
that render it — a migration script, an audit export, a launch dashboard. Both
need an editor's (or admin's) credential and answer nothing to an anonymous
caller or a viewer key, so they never belong in a delivery site's config.

* **Version history** — `GET /api/content/:type/:id/revisions` lists a
  document's revisions (who, when, which fields), `…/revisions/:version_id`
  returns one revision's changes plus the full document as it stood then, and
  `POST …/revisions/:version_id/restore` reverts the content to it (a
  `:read_write` key; a read-only key is refused). Keyed by document id, paged
  with a cursor. See [api.md](api.md) → "Version history (revisions)".
* **Content releases** — `GET /api/json/releases` (`?include=items`) shows what
  is scheduled to go live together, when, and what each release will publish or
  take down. Read-only: releases are shipped from the console. See
  [json-api.md](json-api.md) → "Content releases (read-only)".

To show a visitor "what this page said on a date", use the public
point-in-time read (`GET /api/content/:type/:slug?as_of=`), not revisions: it
serves only what was *published* at that instant, to anyone.

## Caching

Anonymous reads of the main delivery surfaces are shared-cacheable: fired
artifacts (`public, max-age=300`), and JSON:API, GraphQL queries over `GET`,
`/api/search` and `/api/site` (`public, max-age=60, stale-while-revalidate=60`). Each carries an
`ETag`; send it back as `If-None-Match` and an unchanged response is a bodyless
`304`. The full table, the headers and CDN setup are in
[api.md → Caching and CDNs](api.md#caching-and-cdns).

What that means for a front end:

* **Read delivery anonymously if you want it cached.** Any credential — an
  `Authorization` header (including a delivery API key), an unlock grant, even a
  cookie — makes the response `private, no-store`. That is deliberate: an
  editor's token sees drafts on the same URLs, so its answer must not land in a
  shared cache. If a build or server needs a key, keep it off the requests your
  CDN serves to readers ([Delivery sites](#delivery-sites-an-api-key-widens-what-you-see)
  has the other reason to).
* **Query GraphQL with `GET` for cacheable reads.** `POST /gql` is never cached.
  Put the document (and `variables`, JSON-encoded) in the query string — a
  document sent in a `GET` body is never cached — and a query that returns
  `errors` is not cached either.
* **A publish shows up within the `max-age`**, or at once if the operator set
  `KILN_CDN_PURGE_URL`, which purges the site's `Surrogate-Key`/`Cache-Tag` on
  every publish, unpublish and live edit (not on taxonomy or schema edits,
  which age out). Static builds and ISR should still
  rebuild from [webhooks](webhooks.md); the purge only covers the CDN in front of
  Kiln. To find out whether your rebuilt page went live, put a `kiln-revision`
  meta tag on it and have a Kiln admin approve its address: Kiln then requests
  the page after each change and records what it showed
  ([Check that the page really changed](webhooks.md#check-that-the-page-really-changed)).
* **Don't build your own ETag from fields.** On JSON:API, GraphQL, search
  and fired artifacts, Kiln's is a digest of the response body, so it already
  changes whenever anything in the body does, and only then: keying on
  `updatedAt` or an id misses a re-render after a Kiln upgrade, which changes
  the body without touching either ([After a Kiln upgrade](#after-a-kiln-upgrade)).
  A page rendered by Kiln itself has a weak `ETag` (`W/"…"`) that also names
  the build serving it and the site's base URL, so it moves on every deploy
  that changes Kiln's code, dependencies or assets, and when the site's
  custom domain or slug changes. Send it back as it came, with or without the
  `W/`: either revalidates.

## Analytics: your fetches are what get counted

A successful `GET /api/content/:type/:slug` records a view against that
document, so a headless site's traffic appears at `/editor/analytics` instead of
reading as zero. There is nothing to install: no beacon, no cookie, no client
JS. Counting happens server-side on the request you already make, and stores
only the same aggregate counters the rendered site uses — no visitor data. (For
the same reason there is no ingest endpoint to POST your own numbers to; see
[advanced-analytics-plan.md](advanced-analytics-plan.md) → "Privacy constraints".)

What that number means depends on how you cache, so read it as a **floor rather
than a census**:

* **Your cache absorbs readers.** With ISR, a CDN in front of your frontend, or
  a static build, you fetch once and serve that document to everyone until it
  expires. Those readers are invisible to Kiln.
* **A build-time fetch counts a deploy**, not a reader. A CI pipeline that
  prerenders every page inflates counts by one per page per build.
* **Each surface counts separately.** Rendering a page from `?surface=json` plus
  `?surface=json_ld` is two views of one document.
* **Revalidation counts.** A conditional request that gets a `304` still counts
  — the client is actively serving that document. Excluding it would make a
  CDN-fronted site report near-zero.
* **Point-in-time reads do not count.** `?as_of=` is a history query, not a
  delivery. Neither does `GET /api/sync`: a mirror's fetch is replication, and
  counting it would credit every document on every snapshot.

The stored counters have no surface dimension, so headless and rendered views
sum together in the dashboard. If you export metrics, the
`kiln_cms.analytics.view.count` telemetry counter is tagged with `surface`
(`"html"` for the rendered site, otherwise the fired surface name), which is
where the two can be told apart.

If you need true reader counts, that has to come from your own frontend's
analytics — Kiln deliberately cannot see the browser.
