# Localization workflows

KilnCMS models multilingual content **one record per locale**: variants share
a slug (`unique [slug, locale]`), each with its own blocks, SEO fields,
custom fields, and workflow state. Configure locales in
`config :kiln_cms, :i18n` (`default_locale` + `locales`); non-default locales
are served under a `/<locale>/…` URL prefix, delivery emits hreflang
alternates from the `published_translations` read, and search stems each
locale with its own text-search config.

On top of that model, the **workflow layer** (`KilnCMS.CMS.Translations`)
answers the editorial questions it raises. Everything below works identically
for compiled content types and admin-defined dynamic types (D17).

## Fallback chains — what a missing translation serves

Because a translation is a separate record, a locale nobody has translated yet
is a *missing document*. Each site decides what readers get instead, at
**`/editor/locales`** (admins): per locale, one of

- **the default locale** — no chain configured; what the built-in site has
  always done;
- **these locales, in order** — e.g. `fr-CA → fr → en`, tried as written, with
  no silent last hop to the default;
- **never** — a missing translation is a 404.

The operator default sits underneath, for sites that have not saved their own:

```elixir
config :kiln_cms, :i18n,
  default_locale: "en",
  locales: ["en", "fr", "fr-CA"],
  fallbacks: %{"fr-CA" => ["fr", "en"]}
```

The same chain applies on the built-in site, the artifact API, `/api/resolve`,
JSON:API `by-slug`, GraphQL `*BySlug`, and — for configured chains only —
navigation menus. On the built-in site, `/fr-CA/about` served in French keeps
the reader's language around the article and marks the article itself:
`<html lang="fr-CA">` and `Content-Language: fr-CA` for the chrome,
`<article lang="fr">` and `x-kiln-locale: fr` for the document (see
[public-theming.md → Which language the page text is in](public-theming.md#which-language-the-page-text-is-in)). Headless callers can narrow it per request
(`?fallback=false`, `?fallback_locale=`) and always get told which locale was
served; the API side is documented in [api.md → Locale fallback](api.md#locale-fallback).

A variant a reader may not open (audience-gated, passphrase-locked) is skipped
along the chain like a missing one. The chain is resolved per *locale*, not
per document, so field-level localization (below) resolves each `:fallback`
field along the same chain.

## Field-level localization — shared and inherited fields

Every variant is a whole document, which is right for pages that differ
between languages and wasteful for the fields that do not: one product
photo, one price, one category, copied by hand into every translation until
the copies drift. Since 1.1 (#1327) a field can say how it relates to the
other locales:

| Mode | What it means |
|---|---|
| `:localized` (the default) | Each variant holds its own value, as every field always has. |
| `:shared` | One value for the document. The default-locale variant owns it; when that variant publishes, the value is copied into every other variant. On a translation the field is read-only in the editor. |
| `:fallback` | A variant may leave it empty. Readers then get the value from the first variant along the site's fallback chain that has one. The editor shows that value as the field's placeholder. |

Nothing is shared or inherited until a site opts a field in, so a site that
does not see no change. Where each kind of field opts in:

- **Custom fields** — *Across locales* on the Fields screen (`/editor/fields`),
  stored as `FieldDefinition.localization`.
- **Block fields** — a block module declares it on the field, independently of
  `translatable:` (which says whether a translator sees the text):

  ```elixir
  block :product_card do
    field :name, :string
    field :image_url, :string, translatable: false, localized: :shared
    field :caption, :string, localized: :fallback
  end
  ```

- **Fields of the core `image`, `video` and `audio` blocks** — a site cannot
  edit those modules, so the operator config takes the block's type string
  (#2270):

  ```elixir
  config :kiln_cms, :i18n,
    block_fields: %{"image" => [shared: [:media_id, :url], fallback: [:alt, :caption]]}
  ```

  Enabling `:shared` overwrites translations' own values on the next source
  publish; read
  [Making core block fields per-locale](field-level-localization.md#making-core-block-fields-per-locale-2270)
  first.
- **Record attributes** of an overlay content type — the `localization:`
  option:

  ```elixir
  use KilnCMS.CMS.Content,
    type: :product,
    excerpt?: true,
    localization: [shared: [:featured_image_id, :category_id], fallback: [:excerpt]]
  ```

  `shared:` may name `excerpt`, `seo_title`, `seo_description`,
  `seo_keywords`, `seo_image`, `category_id` and `featured_image_id`;
  `fallback:` the text fields and `seo_image`. The title, slug, locale and
  canonical URL are always per locale.
- **Tags and curated related content** (#1859) — the same `shared:` list
  (and the operator config below) may name `:tags` and `:related`:

  ```elixir
  localization: [shared: [:tags, :related, :category_id]]
  ```

  Tags have no locale, so a translation gets the source's tag set as it is,
  by reference; no tag is changed. Related content is resolved per locale:
  each of the source's targets becomes its document's variant (same slug) in
  the translation's locale, or, when the target has none, the first variant
  along the site's fallback chain, as `?fallback=site` would pick it. A
  target with no variant on the chain is left out. The source's order is
  kept. Neither can be `fallback:`.
- **Record attributes of the core types** — a site cannot edit `page` or
  `post`'s `use` line, so the operator config takes the same list per type:

  ```elixir
  config :kiln_cms, :i18n,
    field_localization: [page: [shared: [:seo_image], fallback: [:seo_description]]]
  ```

  `page: [shared: [:tags, :related]]` shares the core page type's tags and
  related content the same way.

### What happens, and when

- **Shared values are copied when the default-locale variant publishes** —
  *Publish*, a scheduled publish, *Publish changes*, or a live edit through the
  API. Its pending working copy is not shared: the copy is held until
  *Publish changes*, like everything else in it
  ([working copy](working-copy.md)). A translation that publishes later takes
  the source's current values then. A source that is not published shares
  nothing.
- The copy is an ordinary versioned write on each translation
  (`:sync_shared_fields`), so its history shows it, `/api/sync` reports it,
  a published translation is re-fired and sends its `updated` webhook. Block
  fields are matched by the block id a translation shares with its source,
  at any depth: a block nested inside a `columns` block is shared and
  inherited the same as a top-level one, and the editor shows it read-only
  or with its inherited placeholder the same way. A block the translation
  deleted is skipped.
- A translation with a **pending working copy** gets the value in the copy
  too, so its next *Publish changes* does not put the old value back, and the
  lost-update guard does not count the copy as a conflict.
- **Renaming a shared custom field while its values are being copied** loses
  nothing (#3876). The copy notices that the fields changed, and its job runs
  again with the new name, so translations keep the value and still get the
  source's latest one.
- **Inherited values are filled where a variant is turned into something a
  reader sees**: the fired artifacts (whose `:json` body names what was filled
  under `inherited_fields`), the public page, and the search text. The row
  itself keeps what the translator saved. JSON:API and GraphQL serve the
  inherited values through the `inherited_fields` / `inheritedFields` field,
  only when a client asks for it. Only a published, unlocked variant that is
  at least as public as the one being filled is inherited from.
- A publish re-fires the published translations that might inherit from it,
  and saving the chain at `/editor/locales` re-fires every published
  translation of a type that declares a `:fallback` field. A chain save, or a
  publish of the source, made while the job from the previous one is still
  running queues another run after it, so the translations end up with the
  latest chain and values (#3360). Before 1.15.0 the running job absorbed the
  later change, and the translations kept what that job had read until the
  next edit.
- Changing a custom field's *Across locales* to or from **Inherited when a
  translation leaves it empty**, or deleting a field set to it, re-fires the
  type's published translations, so their artifacts show the inherited value,
  or stop showing it, straight away (#2905). The default-locale variants are
  not re-fired: they end every chain and never inherit. A switch between
  **Translated per locale** and **Shared: one value, set in the default
  locale** re-fires nothing, because a shared value is copied when the source
  publishes.
- **Coverage** ignores the copy: a shared value landing on a translation is
  not someone translating it, so an outdated translation stays *Outdated*.
- **XLIFF** leaves shared fields out of the file, both ways.

### Limits

- A shared related link is resolved when the copy runs. A translation
  linked to the English variant of a target (because the target had no
  French one) keeps that link after the target's French variant is created,
  until the source or the translation next publishes.
- On a translation, the tag picker and the related picker are read-only, and
  a write that changes the tag set or the related list is refused like any
  other shared field — whether it sends the complete set (`tag_ids`,
  `related_<type>_ids`) or the `add_*` / `remove_*` verbs. Tags compare as a
  set, the related list in order. Re-sending the current links passes.
- On a translation, a write that changes a shared field — a JSON:API
  `PATCH` or `POST`, a GraphQL mutation, `:autosave`, the working copy — is
  refused with a validation error naming the field and the source locale
  (#1860). Only a value the next shared-value copy would overwrite is
  refused: one that differs from the source's and, on an existing
  translation, from its own current value. Re-sending the stored value
  passes, as does setting the source's, so a translation that kept its own
  value from before the field became shared stays editable. A media or
  reference custom field compares by the id it points at. With no source
  variant, nothing is refused.
- *Translate*, duplication and the content import copy stored rows and are
  not judged: an exported translation may hold its own value from before a
  field became shared, and the next copy settles it.
- *Publish changes* is not judged. A working copy saved while a field was
  still localized can hold its own value for it after the field becomes
  shared; publishing the copy puts that value live until the source's next
  publish copies the source's value over it (into the live page and any
  pending copy alike).

The design — and why one record per locale stays — is in
[field-level localization](field-level-localization.md).

## Coverage & staleness

`Translations.coverage(kind, record, actor: user)` reports, per configured
locale: the variant (or `:missing`), its workflow state, and whether it is
**outdated** — a non-default-locale variant whose default-locale source was
updated after the translation's last edit. This is the standard lightweight
heuristic (any edit of the translation clears it); it deliberately does not
try to diff field-level changes.

Two UIs surface it:

- **`/editor/translations`** — the coverage dashboard: content grouped by
  `(type, slug)`, one chip per locale (published / draft / in review /
  archived / **+ missing**, with an *Outdated* marker). Chips link to each
  variant's editor; a **+ missing** chip creates the draft translation in
  place, for editors who may author that type. The nav link only appears when
  more than one locale is configured.

  The dashboard lists, per content type, the **200 slugs most recently edited
  in any locale**, and every variant you can read of each of those slugs. A
  row therefore shows every locale it has, and is represented by its
  default-locale source when there is one (which is what its export checkbox
  translates from). A slug that exists only in a non-default locale takes a
  place like any other. Before 1.13 the window was the 200 newest *records*,
  so an older translation of a listed slug could show as **+ missing** and
  fail with "Couldn't create that translation." when clicked (#2761).
- **The content editor's Translations panel** — the same per-locale view for
  the record being edited, with edit links and create buttons.

## One-click translations

`Translations.create_translation!(kind, record, "fr", actor: user)` (the
"Create translation" buttons) duplicates the source's content into a new
**draft** in the target locale: title, slug, blocks (copied through their
storage shape, **keeping the source's stable block ids**), excerpt, SEO
fields, audience, custom fields, category, and tags. Workflow state,
schedules, and published artifacts start fresh; `canonical_url` is
locale-specific and intentionally not carried over. Creating a variant that
already exists fails on the `[slug, locale]` identity.

Block ids are shared across locale variants on purpose: a variant is the
*same document in another language*, every consumer of a block id is already
scoped to one record, and shared identity is what lets an XLIFF trans-unit
address a paragraph across the pair (see below).

The payload mechanics live in `KilnCMS.CMS.ContentCopy`, shared with the
**Duplicate** action (`KilnCMS.CMS.Duplication`, #471) — the same clone the
other way round: a duplicate keeps the locale and regenerates the slug, where
a translation keeps the slug and changes the locale. A duplicate *is* a
different document, so it still mints fresh block ids.

## Translation vendors — XLIFF 2.0 export/import

Everything above is in-house translation. To send content to Smartling,
Lokalise, Crowdin, Phrase, or a freelancer with a CAT tool, the coverage
dashboard also speaks **XLIFF 2.0** (`KilnCMS.CMS.Xliff`, #502) — the
interchange format all of them read. A direct vendor-API connector is then a
thin plugin on top of this seam rather than a second content pipeline.

On `/editor/translations`: pick a **Target locale**, tick the rows to send, and
**Export N selected** downloads one XLIFF document with a `<file>` per record.
A row with no default-locale source has its checkbox disabled ("No en source
to translate from", naming your default locale). Each download is in the site's
**Security log** as **Translation file exported**, with who took it, how many
items and the target language, since the file can hold unpublished text
([The security log](security-events.md#what-is-recorded)). Upload the
returned file with **Import XLIFF** and it is applied to the target-locale
draft — created through the same one-click path if it does not exist yet.

    {:ok, %{xliff: xml}} = Xliff.export("post", post, "fr", actor: user, tenant: org)
    {:ok, [report]}      = Xliff.import(xml, actor: user, tenant: org)

### What becomes a trans-unit

Title, excerpt and the SEO fields, plus every block field a block declares as
prose. Translatability is a property of the **field**, declared in the block
DSL, so a plugin block (D18) gets the same round trip as a core one:

```elixir
block :callout do
  field :heading, :string                                  # prose by default
  field :body, :rich_text                                  # prose by default
  field :media_id, :string, translatable: false            # an identifier
  field :items, {:array, :map}, translatable: [:label]     # named map keys
  field :legacy_html, :string, translatable: :unsupported  # reported, not sent
end
```

`:string` and `:rich_text` are prose unless a field says otherwise;
`{:array, :map}` fields opt in by naming their keys; `:unsupported` marks text
this exporter cannot round-trip safely (an opaque legacy payload) and makes
the export **report** it rather than drop it silently. Rich text is segmented
per Portable Text block, with tables segmented per cell.

A `rich_text` block whose prose still lives in the transitional `legacy_html`
(stored TipTap HTML, pre-Portable-Text content) **is** exported (#1106): the
HTML is converted through `KilnCMS.Blocks.PortableText.from_html/1` and cut
into the same `….body.k:b0` units the editor's own body would give, inline
markup becoming the same `<pc>` codes — never raw tags a vendor could break.
On import the translation lands in `body` as Portable Text (and the target's
stale HTML is cleared, as any save does once `body` is authoritative): the
source keeps its HTML, the translation is born migrated, and only the blocks
the file actually addressed are touched. What is still reported rather than
sent is a `custom` block's `content`/`data` — an untyped map has no
defensible extraction rule, so the operator sees the block and field named
in `warnings` and translates it by hand.

### Unit ids

A unit id is a path built on identity, not position, so a file that comes back
after the source has been edited still lands:

    title                          a record field
    b:9f3c….text                   a block field, by the block's stable id
    b:9f3c….body.k:b2              one Portable Text block, by its _key
    b:9f3c….body.k:b2.r0c1         one table cell
    b:9f3c….items.i-0.question     one key of one map-array item
    b:9f3c….columns.i-0.b-0.text   a nested `columns` child

Every character is an XML `NameChar`, because XLIFF 2.0 types `unit/@id` as
`xsd:NMTOKEN` — a tool that validates on ingest rejects the whole document, not
the offending unit, so `/` and `#` are not available as separators.

Three segments are positional rather than identity-based: map-array items
(`i-0`), table cells (`r0c1`), and nested `columns` children (`b-0`, because
they are raw maps and only the content editor stamps them an id — #865/#954).
A unit whose path contains one is reported under `by_position` even when it
matched exactly, because the match was only as good as the ordering having
held. Their *parents* are still addressed by identity, so reordering top-level
blocks is safe either way.

Formatting travels as XLIFF inline codes (`<pc>`) carrying the Portable Text
mark name. A link's href goes into `<originalData>` as context only: the
importer restores links from the `markDefs` the record already holds, so a
returned file can reword an anchor but **cannot retarget a link**.

### What an import tells you

Every unit id in the file lands in exactly one of `applied`, `unchanged` or
`unknown`, and the dashboard renders all of them. `untranslated` counts the
units the vendor left empty — an empty `<target>` never clears a field,
because a partial delivery is normal while a job is in progress.
`by_position` flags units whose match depended on ordering rather than
identity — a positional path segment, or the whole-record fallback used for a
translation created before block ids were shared across locales. Those are
worth a look, because position is right only while the two trees are shaped the
same.

That fallback is **all or nothing per record**: it applies only when not one
unit id in the file matches a block in the target. Mixing the two per unit is
what puts a paragraph in the wrong place — a block the target no longer holds
frees its index for its neighbour, whose slot then matches an address belonging
to something else.

Formatting is protected but not free: a returned file can move an inline code
around a sentence, and a code it drops takes its mark with it. Marks the file
invents are filtered out rather than stored dangling.

**If an import stops halfway**, for example with "We couldn't check your access for
a moment", import the same file again. A file with several documents is applied one
document at a time, so the first ones may already be stored and no report says
which. The second import finds the drafts the first one created, writes nothing
where the text already matches, and reports every document. If somebody edited one
of those translations in between, it gets the text of the file again, as with any
import; its version history keeps the edit.

Applying a file moves the target's `updated_at`, so the document stops
reporting as *Outdated*. Staleness is document-level here by design — Kiln
does not track it per unit, and an import cannot invent that.
