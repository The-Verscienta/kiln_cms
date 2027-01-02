# Extending the content model

KilnCMS is built around editorial content (title/slug/SEO + a rich block tree),
but real projects also carry **structured reference data**, **relations that
carry data**, and **consumer-facing access tiers**. This guide covers the three
mechanisms that close that gap without forking the core model.

These exist because of decision **D4** (content *types* are compile-time Ash
resources, not a runtime meta-model). They make *fields*, *links*, and *access*
data-driven while keeping types — and their strong guarantees — in code.

## 1. Custom fields (admin-UI-defined schema)

Add typed fields to a content type from the admin UI (`/editor/fields`, admin
only) — no migration, no code change. This is the Directus "add a field in the
UI" workflow, scoped to fields.

- **Define**: `KilnCMS.CMS.FieldDefinition` rows describe each field
  (`content_type`, `name`, `label`, `field_type`, `required`, `options`,
  `allow_custom`, `format`, `option_labels`, `section`, `width`, `widget`, `step`, `prefix`, `suffix`,
  `target_type`, `target_types`, `multiple`, `min_items`, `max_items`,
  `max_sources`, `on_target_delete`, `inverse_label`, `inverse_name`,
  `schema_org_property`,
  `link_of_id`, `group_of_id`, `flex_of_id`, `item_setting`, `help_text`, `position`, `default`, `compute`,
  `private`, `validation`). Field types: `:string`,
  `:text`, `:integer`, `:float`, `:boolean`, `:date`, `:datetime`, `:url`,
  `:select`, `:media`, `:reference`, `:group`, `:flexible` (see
  "Build flexible content in the admin"), `:user`, `:geolocation`,
  `:datetime_range`, `:recurrence`, `:computed`, the six format types
  `:email`, `:telephone`, `:color`, `:slug`, `:time` and `:json` (see
  "Built-in format types" below) and the composite `:range`, `:key_value` and
  `:link` (see "Range and key-value and link fields") and the structured
  `:address` (see "Address fields") and `:business_hours` (see "Business hours
  fields") — plus
  anything a plugin registers (see
  [plugin-extensibility.md](plugin-extensibility.md)).
- **Required fields (`required: true`)**: every create or save that sends
  `custom_fields` refuses a blank value. The one exception is the row the
  content editor creates when a writer starts a new document. It is created
  before the writer has seen the fields, so a required field with no `default`
  starts out blank. The editor's first save asks for the value, and
  `:publish` and `:publish_scheduled` refuse a document while a required
  field is blank ("Role (role) is required before publishing").
- **Private fields (`private: true`)**: a value for the site's editors and
  admins only. It is edited like any other field and stored with the rest,
  but it is left out of every fired artifact (so the delivery API,
  `/api/sync`, `?expand=`, static export and webhooks never carry it) and
  out of every read by anyone below editor — anonymous callers, viewers, API
  keys without editor rights — over JSON:API, GraphQL and MCP. Nothing public
  is derived from it either: a computed field cannot read it, and a slug or
  SEO pattern's `[field:<name>]` reads it as empty. Below editor,
  `custom_filter` and `custom_sort` treat it as an unknown field, so a value
  cannot be probed, and the schema export does not describe it. Those readers
  get only the keys the type defines and does not mark private, so a stored
  key that no field declares is left out for them too, and they can't filter
  or sort by the whole `custom_fields` map
  ([json-api.md](json-api.md) → "Custom fields"). Only the
  plain top-level types can be private (`KilnCMS.CMS.PrivateFields.types/0`),
  and a private field cannot also be `searchable`, `names_record`,
  `deliver_plain`, `deliver_portable`, `deliver_llm` or `:fallback`-localized: each of those copies the value
  somewhere public, so the combination is refused. Flipping it re-fires the
  type's published documents. A role or member's `field_read_grants` can hide
  a private field from some editors too (admins always see it); see
  [Per-custom-field grants and read restrictions](granular-rbac.md#per-custom-field-grants-and-read-restrictions).
- **A person on the site (`:user`)**: a console account — an admin, or a
  member with any role — stored as the user's id and picked in the editor
  from the site's people. It is always private, as Kiln never delivers a
  console account. A value must name someone on the site when it is written.
  With **Several people** it holds a list of them
  ([Let a person field hold several people](#let-a-person-field-hold-several-people)).
- **Single image or gallery**: a `:media` field holds one image by default
  (stored as an `%{"id", "url", "alt"}` snapshot). With `multiple: true` it
  is a **gallery**: an ordered list of those snapshots, filled in the editor
  from the library drawer's multi-select and reordered tile by tile. Flipping
  the setting reshapes stored values: a single image becomes a one-image
  gallery, and a gallery keeps only its first image.
- **Sections**: a field's `section` files it under a heading in the content
  editor's Custom fields panel ("Identity", "TCM properties", "Safety"), so a
  type with many fields reads as a few sections instead of one long scroll.
  Every field naming the same section sits under one heading, at the place of
  the section's first field in `position` order; a field with no section
  renders bare where it falls. By default a section is a collapsible
  **accordion**: it starts open when its fields already hold a stored value
  (on a record with none, the first section does), always when one of its
  fields has an error, and closed otherwise; each heading counts its filled
  fields, and *Expand all* / *Collapse all* act on every accordion. An admin
  can lay a section out instead as an always-open **fieldset** or as one
  **tab** of the type's tab set, and pin when an accordion starts open
  (`KilnCMS.CMS.FieldSection`, see "Lay out custom fields as tabs,
  fieldsets or columns" below). A collapsed section's or unselected tab's
  inputs still submit. Editor-only: the value, its delivery and its
  validation are unchanged, and the schema export reports the section as
  `x-kiln-section` (with `x-kiln-section-display` for a fieldset or a tab).
  Record-level fields only — a link field or group sub-field sits inside its
  parent.
- **Width**: a field's `width` (`:full`, the default, `:half` or `:third`) is
  how much of its section's row its input takes in the content editor, so
  short inputs can sit side by side. Below the small breakpoint every field
  takes the full row. Editor-only like `section`, and record-level fields
  only: a link field or group sub-field is always `:full`. It is not part of
  the JSON:API or GraphQL field-definition shape; the schema export reports a
  narrower field as `x-kiln-width`.
- **Editor input (`widget`)**: some fields can be filled in more than one
  way — a single select as a dropdown, radio buttons or a row of buttons;
  several terms as tags or checkboxes; plain text on several lines or one; one
  reference by searching or from a dropdown list; a plugin type's own. The
  field's `widget` names the admin's choice, `nil` being the type's default
  (the input every field had before). Editor-only: what is stored, validated
  and delivered is the same whichever input is chosen, and the schema export
  reports a chosen one as `x-kiln-widget`. A group's sub-field, or a flexible
  item type's, has the same choice where its row can draw it (a select, plain
  text, a number with both bounds, an item's reference, a plugin type's own), and so does a link
  field that is a select or plain text. See
  [Choose how editors fill in a field](#choose-how-editors-fill-in-a-field).
- **Number options (`step`, `prefix`, `suffix`)**: an `:integer` or `:float`
  field can set how far the editor's arrows and slider move at a time
  (`step`, above 0; a whole number on an integer field, and no wider than
  the span between `validation.min` and `max` when both are set) and a short
  `prefix` or `suffix` (at most 16 characters each, "$", "kg") drawn beside
  the input. They are editor-only hints: the value is stored and delivered as
  a plain number, `step` is **not** enforced on save (a value off the step is
  still saved), and only `validation.min` and `max` bound a value. All three
  clear on any other type. Only the core `:integer` and `:float` types read
  them; a plugin field type never carries them. See
  [Show a number as a slider or with a unit](#show-a-number-as-a-slider-or-with-a-unit).
- **Option labels**: a `:select` field's `options` are the stored values —
  often codes such as `transforming_phlegm` — and `option_labels` maps any of
  them to what an editor reads (`%{"transforming_phlegm" => "Transforming
  phlegm"}`). The editor's select, tag picker and link and group inputs show
  the label; filters, the delivered value and API clients keep the value. A
  write that names a label (ignoring case) stores its value. An option with
  no label is its own label, a label whose option is removed is dropped, and
  a field that stops being a select keeps none. In the fields admin, write
  `value | Label` on an option's line (a label may hold commas).
- **One choice or several terms**: a `:select` field holds one of its
  `options` by default. With `multiple: true` it holds **several terms**: a
  JSON list of strings, in the order the editor arranges them, picked in a
  tag-style picker (chips, a text box with suggestions, drag to reorder) and
  bounded by `min_items` / `max_items`. Terms are trimmed, blanks and repeats
  drop out, and each must be one of the `options` — unless `allow_custom` is
  set, which makes the vocabulary **open**: editors add new terms, `options`
  become suggestions (and may be empty), and the picker also suggests the
  terms already used on the type (`KilnCMS.CMS.SelectTerms`). A new term
  never joins `options`; that list stays the admin's. A JSON-encoded list
  sent as a string (`"[\"a\",\"b\"]"`) is refused rather than stored as one
  term. `custom_filter[<field>]=<term>` asks whether the list contains the
  term (`in` for any of several, `not_eq` for none; `has`, `has_all`,
  `has_none` and `count` work too, see
  [json-api.md](json-api.md#lists-of-values)); the field is not
  sortable. Flipping the setting reshapes stored values (one choice → a
  one-term list; a list → its first term). Only a record-level select can
  hold several terms — not a link field or a group sub-field. To move terms
  stored as JSON in a `:text` field, see
  [field-conversion.md](field-conversion.md).
- **One line or a list of phrases**: a `:string` field holds one line by
  default. With `multiple: true` it holds a **list of phrases** — symptoms,
  indications, synonyms, services — as a JSON list of strings, in the order
  the editor arranges them, bounded by `min_items` / `max_items`. Each item is
  free text, edited in its own input (add, remove, drag to reorder); pasting
  several lines into the add box adds one item per line, and an item written
  with line breaks (an API client's `"a\nb"`) is stored as one item per line.
  Items are trimmed, blanks and repeats drop out, and a JSON-encoded list sent
  as a string is refused. It filters as every list does (`eq` is "contains",
  plus `has`, `has_all`, `has_none` and `count`; see
  [json-api.md](json-api.md#lists-of-values)), is not sortable, and a
  `names_record` list names the record by each
  of its items (a list of synonyms). Not a `:group` with one sub-field: that
  stores `[{"value": "fatigue"}]`, and every client would have to read it so.
  Record-level fields only, as for a multiple select.
- **One value or a list of values**: an `:integer`, `:float`, `:date`,
  `:datetime`, `:time`, `:url`, `:email`, `:telephone`, `:color` or `:slug`
  field holds one value by default. With `multiple: true` it holds a **list**
  of them — the dates of an event, a product's sizes, a clinic's phone
  numbers — as a JSON array in the order the editor arranges them, bounded by
  `min_items` / `max_items`. Each item is checked and tidied exactly as the
  single field would be, and stored JSON-native: numbers as numbers, dates
  and times as their ISO strings (`[3, 3, 7]`, `["2026-03-01",
  "2026-03-08"]`). Numbers keep repeats; every other type drops an item that
  repeats one already in the list once both are tidied (`#FFF` and `#ffffff`
  are one colour). The full rules, the editor and the filters are in
  [Make a field hold a list of values](#make-a-field-hold-a-list-of-values).
  Record-level fields only. A plugin field type can be a list too when it
  opts in ([Let a plugin field type take a list](#let-a-plugin-field-type-take-a-list)).
  A `:user` field can hold several people, with rules of its own
  ([Let a person field hold several people](#let-a-person-field-hold-several-people)).
  `:boolean`, `:text`, `:json`, `:computed`, `:recurrence`, the
  composite types and plugin types that don't opt in cannot be lists; for a
  list of composite values use a repeating `:group`.
- **Rich or plain text**: a `:text` field's `format` is `:rich` by default —
  the editor shows TipTap with a short toolbar (paragraphs, bold, italic,
  links, bulleted and numbered lists), and the HTML is sanitized on write to
  the rich-text block's allow-list (`KilnCMS.CMS.TextFormat`). Text with no
  markup, and well-formed markup that uses only what the allow-list keeps, are
  stored byte for byte; anything else is stored as the sanitizer writes it. In a
  value that is JSON data, each `<` is written as `\u003c`, which decodes to the
  same data. A `<` that starts no tag is markup to the sanitizer as well: `a < b`
  is stored as `a &lt; b`. Shown as HTML it looks the same, but a client that
  prints the field as plain text shows `&lt;`; give that client `deliver_plain`
  (below). The JSON:API, GraphQL and MCP serve the text in the same form, also
  from a record an earlier release wrote. The editor
  keeps the plain textarea for JSON data, and seeds TipTap from plain text by
  paragraph. Opening a record never rewrites a value: only an edit does.
  `format: :plain` keeps the textarea and stores the text as typed, for a
  note or a code. The value is a string either way; the schema export marks a
  rich one `contentMediaType: text/html`. For a client that cannot render
  HTML, two per-field options add a sibling map beside `custom_fields`:
  `deliver_plain` adds `custom_fields_plain.<name>` (tags removed; one line,
  or with its paragraph breaks kept when `plain_breaks` is set), and, on
  a rich field, `deliver_portable` adds `custom_fields_portable.<name>`, the
  value as the Portable Text tree a `rich_text` block's `body` holds
  (`KilnCMS.CMS.PortableFields`). Both are off by default and computed when a
  document fires. The schema export types the Portable Text one by `$ref` to
  `portable_text_block`. `deliver_portable` is cleared on a `:plain` field,
  on any other type, and on a link or group sub-field. See
  [native-apps.md](native-apps.md#rich-text-without-a-web-view).
- **AI-readable outputs (`deliver_llm`)**: on a top-level `:string`, `:text`,
  `:group` or `:flexible` field, `deliver_llm` (**Include in AI-readable
  outputs** in the admin) puts the field's text in the fired `:llm` Markdown
  and in `hasPart` on the fired `:json_ld` main node. Off by default, so no
  existing artifact changes. It is cleared on any other type and on every
  sub-field, refused on a private field, and flipping it re-fires the type's
  published documents. A flagged group or flexible field contributes **every**
  text sub-field, which then goes public. See
  [Put custom field text in the AI-readable outputs](#put-custom-field-text-in-the-ai-readable-outputs)
  and [ADR 0082](decisions/0082-a-fields-text-reaches-the-llm-and-json-ld-artifacts-only-when-its-container-opts-in-with-deliver-llm.md).
- **One reference or a list**: a `:reference` field holds one record by
  default (an `%{"id", "type", "slug", "title"}` snapshot). With
  `multiple: true` it holds a **list of references**: an ordered list of
  those snapshots, in the order the editor arranges them — the gallery's
  shape. A record may appear once (a repeat is refused, naming it), and every
  id must resolve to a record of the target type the writer can read. Blank
  items drop out; an emptied list clears the field. Flipping the setting
  reshapes stored values like a gallery's (one → a one-item list; a list →
  its first item, and the other items' edges go with them), and the fields
  admin warns before a narrowing save. Single references keep their 1.0
  shape. Reverse fields and the rest of the many-to-many work follow in 1.5
  — see [relationships-plan.md](relationships-plan.md).
- **One target type or several**: a `:reference` field names the type it
  links to in `target_type` ("page", "recipe", compiled or dynamic). To let
  it link to records of **several** types, set `target_types` instead — a
  list of type names (`["page", "post", "recipe"]`). Exactly one of the two
  is set; every name must be a content type on the site, once. Each stored
  snapshot names its own `"type"`, so a value is self-describing, and a list
  of references may mix types. A write to a field with several types must
  name each item's type, `%{"id" => uuid, "type" => "post"}` (a stored
  snapshot already does); a bare id is refused, because ids alone don't say
  which type to look in. A field with one type keeps accepting a bare id,
  and ignores a `"type"` it is handed, as before. In the fields admin,
  *Links to* is a set of checkboxes: one ticked type is saved as
  `target_type`, several as `target_types`. The editor's reference picker
  searches every allowed type and shows each result's type. Narrowing the list leaves stored values alone until that record's
  field is next written, when an item of a type no longer allowed is refused
  by name. The schema export reports the allowed types of every reference
  field as `x-kiln-target-types`.
- **Thumbnails in the picker (#3223)**: each search result, each picked row
  and each row of a reverse field shows a small thumbnail of its record's
  **Featured image**, so records with similar titles are easy to tell apart.
  There is nothing to turn on, and no setting per field. The thumbnail is the
  image's generated `thumb` variant, or a video's poster frame. An image
  400 px wide or narrower gets no `thumb` (variants never upscale), so the
  picker shows its original, which is already that small; it never loads a
  larger original. A record shows no thumbnail when it has no featured
  image, when the image is in the trash, or when a wider image has no
  `thumb` variant because its variants were never generated or failed. A video
  without a poster frame, an audio file or a document shows none either. For
  an image whose variants are missing, an admin's **Regenerate variants** on
  `/media` (or
  `mix kiln.media.regenerate_variants --all`, see
  [Bulk regeneration](media-pipeline.md#bulk-regeneration)) writes the
  missing ones. When some rows of a list have a thumbnail, the others keep an
  empty square of the same size so the titles line up; a list where no row
  has one looks as it did before. The thumbnail is decorative (`alt=""`): a
  screen reader hears the same option and row names as before. The native
  editor input **Dropdown list** can't show images, but the row it fills in
  does. The featured image is read with the list, as the editor, in one
  query per type searched, not one per record.
- **Bylines (`schema_org_property`)**: a `:reference` field may say what its
  targets are to the page in schema.org terms, `:author` or `:contributor`.
  The fired `:json_ld` main node then carries one `Person` per readable
  target under that property, in the field's order, and Kiln's own pages
  name them in their JSON-LD and "By" line. Setting or clearing it re-fires
  the type's published documents. Nil by default; cleared on any other type.
  See [Author profiles and bylines](author-profiles.md).
- **Details on each connection (link fields)**: a `:reference` field may
  declare **link fields** — data that belongs to the connection rather than
  to either record: the quantity of each ingredient a recipe connects, the
  role of each author on a book. A link field is a `FieldDefinition` whose
  owner is the reference field (`link_of_id`) instead of a content type, and
  it uses the same coercion and the same `required` / `default` / `:select`
  rules as any field. Only the plain types are offered (`:string`, `:text`,
  `:integer`, `:float`, `:boolean`, `:date`, `:datetime`, `:url`, `:select` —
  `FieldDefinition.link_field_types/0`), and a link field cannot have link
  fields of its own. The values ride on each snapshot as an added `"link"`
  map, and on the connection's edge as its `metadata`:

  ```elixir
  %{"ingredients" => [
    %{"id" => "…", "type" => "page", "slug" => "flour", "title" => "Flour",
      "link" => %{"quantity" => 500, "role" => "main"}}
  ]}
  ```

  A write names an item's link values under `"link"`
  (`%{"id" => uuid, "link" => %{"quantity" => "500"}}`). They merge per
  connection the way top-level keys merge per record: a supplied value is
  coerced, one the item leaves out keeps what that connection stored, and a
  new connection falls to the defaults — so a bare id for a record already
  in the list keeps its link values. A link key no link field declares is
  refused. A connection with no link value has no `"link"` key, and a
  reference without link fields stores exactly what it did before. Renaming
  a link field moves its values in both copies; deleting one removes them;
  deleting the reference field deletes its link fields. In the fields admin
  they are added under the reference as *Details on each connection*; in the
  editor each connected record's row shows one input per link field. Filter
  on them with `custom_filter[ingredients.link.role]=main` (see
  [json-api.md](json-api.md)). The schema export types the `"link"` object
  and lists the names as `x-kiln-link-fields`.
- **Structured rows (group fields)**: a `:group` field holds an object whose
  keys are its **sub-fields** — `FieldDefinition` rows whose owner is the
  group (`group_of_id`) instead of a content type. With `multiple: true` it
  holds a list of those objects (repeating rows: the dosages of an herb, each
  with an amount and a unit), bounded by `min_items` / `max_items` like a
  gallery; without it, one object. Sub-fields take the plain types and every
  `Kiln.FieldType`, built in or a plugin's
  (`FieldDefinition.row_field_types/0`): an address, a link, business hours, a
  plugin's own editor. `:computed` and `:recurrence` are left out, because they
  speak about the whole record, and a group never holds a group, a media item
  or a reference. So each of a clinic's "other locations" can have its own
  address and its own hours.

  A sub-field of several inputs is an object inside its row, checked by its
  type as at the top level (`Hours (locations[1].hours) Monday: needs both an
  opening and a closing time`). One whose inputs are all blank is no value. A
  sub-field holds one value, never a list.

  If the plugin behind a sub-field is removed, its values stay in their rows:
  saving, moving or adding rows keeps them, and a row with nothing else in it
  stays. A save that would lose one, by removing or changing a row of a list
  that holds it, is refused with *can't be changed
  this way: it would lose stored values of "hours"*. Bring the plugin back, or
  delete the sub-field in the fields admin, which removes its values.

  ```elixir
  %{"dosages" => [
    %{"amount" => 1.5, "unit" => "g", "form" => "dried"},
    %{"amount" => 10.0, "unit" => "ml", "form" => "tincture"}
  ]}
  ```

  A list kept as a JSON string in a `:text` field moves into a group with
  `mix kiln.fields.convert` — see
  [Moving JSON-in-text fields to a group](field-conversion.md).

  To move a model's field definitions between environments (staging to
  production) with a diff and dry run, see
  [Syncing field definitions](field-sync.md).

  Each key is coerced by its sub-field with the usual `required` / `default`
  / `:select` rules; a key no sub-field declares is refused, a row whose
  values are all blank is dropped, and a lone object sent to a `multiple`
  group is a one-row list. Errors name their path —
  `Unit (dosages[2].unit) is not one of the allowed options`, rows counted
  from 0. Rows have no identity, so a write that names the group replaces
  all of its rows (leaving the key out keeps them). Renaming a sub-field
  moves its key in every row, deleting one removes it, and deleting the group
  deletes its sub-fields; flipping `multiple` reshapes stored values as it
  does a gallery's. The schema export types a group as a closed object
  (`additionalProperties: false`), in an array when `multiple`, and lists the
  sub-fields as `x-kiln-sub-fields`; `custom_filter` answers only `null` on
  it. In the fields admin a group's sub-fields sit under it, as "Fields in
  each row", added, edited, ordered and deleted in place like a reference's
  link fields; the content editor shows a single group as one set of inputs
  and a repeating one as rows an editor adds, removes and reorders (drag a
  row by its handle, or use its arrows), with each problem shown next to the
  row and sub-field its path names.
- **Reverse fields (the other side)**: a `:reference` field may name what
  its targets call it — `inverse_label` ("Recipes using this ingredient")
  and `inverse_name` (`used_in_recipes`, suggested from the label when left
  blank). Every record of each type the field may point at then shows a
  **reverse field** in its editor: the records connecting to it
  through that field, with each connection's link values, ordered by title,
  ten to a page. Nothing is stored for it; it is read from the reference's
  edges as the editor, so a source the editor could not open is neither
  listed nor counted. The machine name is unique among the reverse fields
  of every type the reference may point at. In the fields admin it is
  *What Ingredient calls this*; GraphQL reads it as
  `referencedBy(inverse: "used_in_recipes")`; the schema export reports
  `x-kiln-inverse` on the reference and `x-kiln-reverse-fields` on each
  target type. `KilnCMS.CMS.ReverseFields` is the reader.
  An editor can also add, remove and reorder connections from the reverse
  field. Each change is an edit of the *source* record (decision D23): its
  own update as that editor, or a save of its working copy when it is
  published, so the source's permissions, validations, history and lock all
  apply. A held change is marked "goes live when *Source* is published", a
  source the editor may not change shows a lock, and a source someone else
  saved in the meantime fails on its own row. When the reference has link
  fields, **Edit details** on a row opens that connection's link values
  (starting from the source's working copy) with **Save details**, the same
  edit of the source (`ReverseFields.set_link/5`): a quantity or role can be
  changed from either side.
- **Item bounds**: on any list (`multiple: true`), optional
  `min_items` / `max_items` bound how many items a value holds once it holds
  any — an empty optional field is still allowed; `required` asks for at
  least one. They are checked when a record's field is written, so tightening
  one leaves stored values alone until then. Both clear when `multiple` does.
- **A limit on the other end (`max_sources`)**: `min_items` / `max_items`
  bound how many records one *source* connects to. `max_sources` bounds the
  other end: how many records may connect to any **one target** through the
  field — "each Author is on at most 3 Books", a seat, a slot, a featured
  place. Blank means no limit. It is checked inside the source record's own
  write, where the connection's edge is written, so every path that connects
  a record is held to it: the editor, an API write, a reverse edit, and
  *Publish changes* on a working copy (an add staged while the target had
  room is refused when it is published if the target filled up meanwhile).
  Only a target the write **adds** is checked — removing or reordering is
  never refused — and every connection counts whatever its source's state:
  a draft or a trashed source holds its slot, because trash keeps the
  connection for a restore. Concurrent writes are serialized per target by a
  transaction-scoped advisory lock, so two records racing for the last slot
  cannot both get it. The refusal names the target and the count ("“Jane
  Doe” is full: it already has 3 of 3 connected"), never the records already
  connected. Tightening the limit leaves existing connections alone; it
  applies to the next add. In the editor's picker a full target is listed
  but disabled, "Full — 3 of 3 connected"; on the target's own page its
  reverse field shows "3 of 3" beside the heading and offers no add while
  it is full. The schema export reports it as
  `x-kiln-max-sources`.
- **Which records can be added (`selection`, #2285)**: a filter on what a
  write may add to the field, set in the relationship form's **Which records
  can be picked** step. It can also let editors create a record from what
  they type. Both have their own sections:
  [Limit what can be picked](#limit-what-can-be-picked) and
  [Let editors create what they type](#let-editors-create-what-they-type).
- **When a target is deleted for good (`on_target_delete`)**: what purging a
  connected record does to this field's connections to it. `:keep` (the
  default, and the behaviour before 1.5) leaves the connection as a broken
  reference until someone edits the referrer. `:clear` removes the purged
  record from every referrer's value — one write per referrer, made by the
  CMS itself inside the purge's transaction, versioned like any edit; the
  other items of a list keep their order and their link data, the edges
  follow, a held working copy loses it too, and a published referrer is
  re-fired, so nothing delivered still names the purged record. `:restrict`
  refuses the purge while any record connects through the field; the trash
  explains why and what to do. All three act on the **permanent** delete
  only: moving a record to the trash keeps every connection, so restoring it
  needs nothing. The nightly purge of old trash leaves a restricted record
  out (the content types' `:purgeable` read), so it stays in the trash,
  without a failed job each night, until it is unlinked. In the fields
  admin the rule is asked as "When a linked *Type* is deleted for good…";
  the schema export reports a non-default rule as
  `x-kiln-on-target-delete`. Both options clear on any field type but
  `:reference`. A rule written by a newer release, met after a rollback, acts
  as `:restrict` until an admin picks one of these
  ([New values in an atom column](releasing.md#new-values-in-an-atom-column)).
- **Several types at once**: tick more than one content type and the form
  creates one definition per type under the same machine name. They are
  separate rows: each is edited, renamed or deleted on its own. The machine
  name fills itself in from the label (`FieldDefinition.name_from_label/1`)
  until you edit it, and a name already defined on any ticked type is refused
  before anything is written.
- **Store**: values live in the `custom_fields` map on each content record.
- **Validate**: `KilnCMS.CMS.Changes.ApplyCustomFields` runs on every write — it
  coerces values to the declared type, enforces `required`, checks `:select`
  membership, and applies defaults. Values are stored JSON-native (dates as
  ISO-8601 strings) so the jsonb column round-trips. A key **no definition
  declares is an error**, not a silent omission: the write fails naming the key
  and listing the fields the type defines. (Copy machinery — restore,
  duplicate, translate, import — passes `context: %{custom_fields: :drop}` and
  drops such keys with a warning instead, since its payload comes from
  elsewhere.)
- **Rename / retire**: renaming a definition moves the stored values to the new
  key; destroying one purges them. Either way no record is left holding a key
  no definition declares — such a key is dropped by whatever writes that record
  next, which is how an unrelated title edit came to be what destroyed an
  editor's prose. (A destroy really does mean the values go: `custom_fields` is
  public, and a deleted definition must stop publishing what was under it. It
  just happens where the admin asked for it. Version history is not rewritten:
  what a later read or restore shows of it is in
  [point-in-time.md](point-in-time.md#custom-fields-in-a-historical-read) and
  [working-copy.md](working-copy.md#comparing-and-restoring-versions).) A live record's pending
  [working copy](working-copy.md) is rewritten in the same statement, so its
  draft value follows the rename too (#2744). The values are rewritten in the
  definition's own transaction (#3372): if they can't be rewritten (a
  malformed stored draft, a lock that fails), the rename or delete is refused
  and nothing changes. The rewrite holds a lock on each record it rewrites until
  the definition commits, so on a large type, saves to those records wait for
  it, and so does any save that gives the field its first value.
  [What a save meets while a field changes](#what-a-save-meets-while-a-field-changes)
  has the outcomes. A rename
  also moves what names the field by its key, in the same transaction (#3374):
  the per-field write and read grants of the site's roles and memberships
  (and, on the default site, the user-level grants of accounts with no other
  site; a member who works by their user-level grants gets
  [a copy on this site's membership](granular-rbac.md#a-field-rename-can-copy-account-grants-onto-a-membership)),
  the conditions and field sort of the site's saved views of that
  type, and the custom-field columns editors picked for that type's content
  list on that site. A saved view that names no type (saved where the list has
  only one) moves too, unless another field of the site has the old name.
  A dynamic type's slug, path alias and SEO patterns and its title template
  move as well (#3902), and so do other fields' formulas, copied defaults and
  selections, on any type (#4027):
  [Patterns follow a rename](#patterns-follow-a-rename). A delete leaves grants as they are: an entry for a field that no
  longer exists grants nothing until a field of that name is defined again.
- **References are edges too**: a `:reference` value is stored as a snapshot
  (`%{"id", "type", "slug", "title"}`) *and* as a `ContentLink` edge
  (`kind: :reference`, `field` the field's name; a list of references has one
  edge per item, `position` its place in the list; `target_type` the item's
  own type, `metadata` the item's `"link"` map) written with the live value
  (#1594; D20 in [content-organization-plan.md](content-organization-plan.md),
  adopted additively — the snapshot stays the value, the edge is added beside
  it, rather than the edge becoming the source of truth as D20 proposed). The edge is
  what answers "what links here" — the editor lists it under *Linked from*,
  and the API serves it through `incoming_links`. A published record's
  working copy holds draft references without edges until they are published.
  See `KilnCMS.CMS.ContentLinks`.
  **A reader only sees the references they could follow.** The snapshot is
  taken whatever state the target was in, so every read leaves out an item
  whose target the reader could not read directly (a draft, a gated or
  passphrase-locked page): a list loses the item, a single-valued field reads
  as `null`. The fired artifact is masked as an anonymous reader; JSON:API and
  GraphQL as the caller, and editors and admins see the value whole. The
  stored value is never changed, and the item reappears once the target is
  readable. See `KilnCMS.CMS.ReferenceSnapshots`.
- **Edit**: the content editor renders one input per definition automatically,
  in a *Custom fields* panel under the blocks.
- **History**: the editor's version compare shows each custom key on its own
  with its label, a typed value (`KilnCMS.CMS.FieldDisplay`) and an
  added / removed / changed pill, and a restore previews itself first, listing
  the stored values it will not bring back as discarded. The stored history is
  unchanged: a version's `changes` still carry `custom_fields` as one whole map.
  The single-revision API read adds `changed_custom_fields`, the sorted keys
  that write added, removed or edited (see [api.md](api.md)).
  See [Comparing and restoring versions](working-copy.md#comparing-and-restoring-versions).
- **Deliver**: `custom_fields` is public, so headless clients get the values.
- **Read typed over GraphQL**: `customFloat(name: "price")`,
  `customString`, `customInt`, `customBoolean`, `customDate`,
  `customDateTime` and `fields(names: [...])` return a field with a GraphQL
  type, with no deploy when an admin adds the field (the schema types the
  accessor, not the name). See
  [headless-graphql-api.md](headless-graphql-api.md#read-custom-fields-typed-by-kind).
  A plugin field type chooses its kind with `graphql_kind/1` (below).
- **Query**: list/search reads accept `custom_filter`/`custom_sort` (JSON:API)
  and `customFilter`/`customSort` (GraphQL) — typed, registry-validated
  filtering and sorting on individual custom fields (see
  [json-api.md](json-api.md) → "Custom fields").

```elixir
# Defined once in the UI (or in code/seeds):
CMS.create_field_definition!(%{
  content_type: :page, name: "spice_level", label: "Spice level",
  field_type: :select, options: ~w(none mild medium hot), required: true
}, actor: admin)

# Then editors just fill it; the value is validated on save:
CMS.create_page!(%{title: "Habanero salsa", slug: "habanero-salsa",
  custom_fields: %{"spice_level" => "hot"}}, actor: editor)
```

### Change the type of a field

Changing a custom field's type converts the values already stored in it (#3881):
in published pages, drafts, unpublished changes and the trash, and inside groups,
flexible items and link fields. If some values can't be kept as they are, Kiln
asks first and changes nothing until you confirm. You need the admin role.

Don't change a type while a new release is rolling out. A server still on the
old release changes the type without converting anything.

1. Open **Fields** (`/editor/fields`) and click **Edit** on the field. For a
   sub-field or a link field, click **Edit** on its own row.
2. Choose the new **Field type** and click **Save** (**Save field** or **Save
   detail** for a sub-field or a link field). The form is locked while
   *Changing the type of Size…* shows. This can take minutes on a large site.
3. If every value converts, you see *Saved.* and you are done. Otherwise a box
   asks *Change the type of Size?*, and nothing has changed yet. It gives:
   - how many values **can't be converted and will be removed**;
   - how many **will be changed for good**: they convert, but can't be converted
     back. Up to three examples show the value now and after the change, cut at
     80 characters;
   - how many documents are affected, and how many of those are in the trash.
4. Click **Change the type** to go ahead, or **Cancel** to go back to the form.
   Editing the form also drops the question.
5. If the numbers changed since you were asked, the box says *The stored values
   changed since you last looked*, shows the new ones and asks again. Otherwise
   you see *Saved.*

Once you have confirmed, you can leave the page and the change carries on. If you
leave before Kiln has asked, a change that would lose values is not made: open
the field again to see its type.

**What the numbers count**

| Change | Stored value | Becomes | Counted as |
| --- | --- | --- | --- |
| String to integer | `5` | `5` | not counted |
| | `five` | nothing | removed |
| | `02134` | `2134` | changed for good |
| Float to integer | `5.0` | `5` | not counted |
| | `5.5` | nothing | removed |
| Rich text to string | `<p>Hi <strong>there</strong></p>` | `Hi there` | changed for good |
| Date-time to date | `2026-03-01T10:30:00` | `2026-03-01` | changed for good |
| Date to date-time | `2026-03-01` | `2026-03-01T00:00:00` | not counted |
| String to select | text that is neither an option nor an option's label | nothing | removed |
| A list to one value | three items | the first item | 2 removed |
| Plain text to a list | three lines | one item per line | not counted, if each line fits |
| To or from an image, a reference, a group or a person; to a computed field | anything | nothing | removed |

- Each item of a list counts as one value. A list that doesn't keep repeats
  drops them, and they count as removed.
- A value that a published page and its unpublished changes both hold counts
  once.
- Blank values are not counted.
- The field's other rules (**Required**, a minimum, a number of items) are not
  applied to the converted values. They apply when the field is next written.
- A flexible field can't change type, and no field can become one.

**Plain text to formatted text.** Switching a text field's **Editing** from
**Plain text** to **Formatted text** keeps the type, but converts the stored
values the same way: each one goes through the clean-up a save of formatted text
does. Text that has nothing to clean up is left as it is and not counted. If
some values would change, Kiln asks *Make Notes formatted text?* with the same
numbers, and **Make it formatted** goes ahead. Switching back to plain text changes no stored value.

#### Values stored by earlier releases

Earlier releases left the values as typed when a field was switched, and stored
some malformed markup unchanged in any formatted text field. A job
(`KilnCMS.CMS.FormattedValuesRepair`) finds the values that a save would store
differently now, on every site, and stores them as the save would. It starts
about ten minutes after each start of Kiln.

**If Kiln refuses your stored signing key after the upgrade,
[accept the key first](provenance.md#if-kiln-refuses-the-stored-rsa-key).** Every
document the job renders again while the key is refused loses its signature.

**Run it yourself right after you upgrade**, once every node runs the new
release. Until it has finished, published documents are delivered as the earlier
release rendered them, with the old text in them. Do the same after you restore
an older backup. You need shell access to the running release. The first command
only shows what would change:

```bash
bin/kiln_cms rpc 'KilnCMS.Release.repair_formatted_values(dry_run: true)'
```

```bash
bin/kiln_cms rpc 'KilnCMS.Release.repair_formatted_values()'
```

- It works through 500 records at a time and keeps what it has done. If it is
  stopped, run it again and it goes on with the rest.
- Published documents it changed, and their translations, are rendered again.
  Webhook endpoints and the change feed hear about each one, now and then more
  than once in a long run. The site's CDN is purged when the documents queued so
  far are done, so a long run can purge it several times. A site you build from webhooks rebuilds those
  pages; one you build by hand has to be built again.
- It writes nothing else. It logs each field at info, with the number of records
  and the first ids.
- What the clean-up takes out stays in the document's
  [version history](working-copy.md#comparing-and-restoring-versions) if a version
  was saved with it. History shows text as it was saved then, so don't print a
  field from it as HTML without cleaning it.
- It also stores a `<` that starts no tag as `&lt;`, so `a < b` becomes
  `a &lt; b`. A client that prints the field as plain text, not as HTML, shows
  `&lt;` from then on.
- A filter with a `<` in it stops matching these values, because it compares the
  stored text. Filter for `a &lt; b` instead of `a < b`, and for `\u003c` in a
  text field that holds JSON.

**Text that holds JSON.** If a text field holds a list or rows written as JSON
(`["mint","sage"]`), don't change its type to a list or a group: the values would
be removed. Add a new field and copy them into it with
[`mix kiln.fields.convert`](field-conversion.md). The question says so too.

**Getting a removed value back.** A value that was saved on a document can still
be looked up in its [version history](working-copy.md#comparing-and-restoring-versions).
A value that was only in unpublished changes can't. Restoring an
older version brings back everything else and
[lists the removed value](working-copy.md#what-a-restore-leaves-out): copy it out
by hand.

**While it runs**, saving a document that uses the field may wait or fail. That
includes the first pass, before Kiln asks. The document can be saved again
afterwards ([What a save meets while a field changes](#what-a-save-meets-while-a-field-changes)).
A change may take ten minutes at most. Past that it is stopped and nothing is
changed.

**After it**, published documents are rebuilt in the background, so pages and the
delivery API may show old values for a short time. Two stored values don't follow
by themselves:

- A computed field, or a title built from fields, that reads the changed field
  keeps its stored answer until the document is next saved. Published output
  works computed fields out again when it is rebuilt.
- The next date of an event, which orders the "what's on" listing, is not
  recalculated when a field becomes or stops being a date range or a recurrence.
  Run `mix kiln.occurrences.backfill` (in a release,
  `bin/kiln_cms rpc 'KilnCMS.Events.Backfill.run()'`). If the type has no date
  range field left, add `--all-types` (`run(all_types: true)`).

**What can go wrong**

| You see | Meaning |
| --- | --- |
| *The stored values could not be checked, so nothing was changed. The server log says why.* | Kiln couldn't tell what would be lost, so it refuses, and there is no way to confirm past it. The log line contains `could not sync`. Usual causes: a plugin's field type failed on a value, the content type or parent field can't be found, or the change passed the ten-minute limit. |
| *Couldn't save the field: the permissions, saved views, list columns, patterns and other fields that name it couldn't be updated, so nothing was changed. The server log says why.* | You renamed the field, and what names it couldn't follow. The log line contains `could not move the grants`. Try again; if it fails again, the log names the cause. |
| *Someone else changed this field while you were editing it, so nothing was changed. …* | The field was changed or deleted since you opened it, or renaming another field changed the formula, default or selection you edited. Open it again. |
| *The change stopped before it finished. Check the field's type in the list, then try again.* | The server stopped the work, for example in a restart. The change was either made in full or not at all. |
| *A field's type is being changed. Wait until that is done, then try again.* | You used another control on the page during the change. |
| `can't be changed: the field holds unique values, and 1 value would be shared by several records as the new type. Make them distinct first` | The field is unique, and two values become the same (`05` and `5` as integers). Edit one of them first. |

<a id="change-a-type-from-code"></a>

#### Change a type from code

`KilnCMS.CMS.update_field_definition/3` converts the values in the same way. It
refuses a change that would lose any, unless the call says how many may go:

```elixir
alias KilnCMS.CMS
alias KilnCMS.CMS.Errors.FieldValuesWouldBeLost

# Three records hold "5", "five" and "007".
{:error, %Ash.Error.Invalid{errors: [%FieldValuesWouldBeLost{} = lost]}} =
  CMS.update_field_definition(field, %{field_type: :integer}, actor: admin)

{lost.removed, lost.rewritten, lost.documents, lost.trashed}
#=> {1, 1, 2, 0}

{:ok, field} =
  CMS.update_field_definition(
    field,
    %{field_type: :integer, remove_at_most: 1, rewrite_at_most: 1},
    actor: admin
  )
```

- **`remove_at_most`** is the number of values that may be removed, and
  **`rewrite_at_most`** the number that may be changed for good. Left out, each
  allows none. A change that loses nothing needs neither.
- **`FieldValuesWouldBeLost`** carries `field`, `removed`, `rewritten`,
  `documents` (affected records, the trash included), `trashed` (how many of them
  are in the trash) and `examples` (up to three `%{from: …, to: …}`). The
  examples are content, so they are left out of the message and of `inspect/1`.
  Don't log them.
- **A seed or script that changes a type** now stops on a database where values
  would be lost. Read the numbers, check them, then pass them as the limits. Don't
  pass a large number to get past the error: the limit is what protects values
  added since you looked.
- **`FieldValuesNotSynced`** means the values couldn't be reached or converted.
  With `subject: :references` (a rename only), it was the grants, saved views,
  list columns, patterns or other fields naming the field that couldn't be moved.
  No limit gets past it. `Ash.Error.Changes.StaleRecord` means the field changed
  since you read it: read it again.
- **Inside your own transaction**, the change has that transaction's time limit,
  15 seconds by default. Give it as long as it would have by itself, and roll back
  on an error:

  ```elixir
  alias KilnCMS.CMS.Changes.SyncFieldValues
  alias KilnCMS.Repo

  Repo.with_timeout(SyncFieldValues.retype_timeout(), fn ->
    Repo.transaction(fn ->
      case CMS.update_field_definition(field, %{field_type: :integer}, actor: admin) do
        {:ok, field} -> field
        {:error, error} -> Repo.rollback(error)
      end
    end)
  end)
  ```

- **Plugin field types.** Each stored value goes through the new type's `cast/2`,
  with the new definition. `{:error, message}` or a blank answer counts the value
  as removed. A `cast/2` that raises, throws, exits or answers anything else
  refuses the whole change, so a bug in a plugin can't delete content. The log
  names the module and the kind of failure, never the value.
- Records get a new `lock_version`, so an API client gets one `412` for the ETag
  it holds. No version, webhook or `updated_at` change is made.

### Change the type of an entry

An entry of an admin-defined type can be moved to another admin-defined type.
The content editor has no control for it: send the new type's id as
`type_definition_id` on an update. Anyone who may edit the entry may move it,
within their field grants.

1. Look up the new type's id with
   `GET /api/json/type-definitions/by-name/recipe`.
2. Send it, with any custom fields of the new type you want to set:

   ```bash
   curl -s -X PATCH http://localhost:4000/api/json/entries/$ID \
     -H 'accept: application/vnd.api+json' \
     -H 'content-type: application/vnd.api+json' \
     -H "authorization: Bearer $KILN_API_KEY" \
     -d '{"data": {"type": "entry", "id": "'$ID'", "attributes": {
           "type_definition_id": "'$NEW_TYPE_ID'",
           "custom_fields": {"serves": "4"}}}}'
   ```

3. Read the entry back: `type_definition_id` is the new type's, and
   `custom_fields` holds what the move kept. It does not carry everything:

| The stored value belongs to | After the move |
| --- | --- |
| A field that is public in the old type, and that the new type also defines | Kept |
| A field that is private in both types | Kept. If the editor making the move may not read it in the old type but could in the new one, it is dropped |
| A field that is private in the old type and public in the new one | Dropped |
| A public field the new type doesn't define | Dropped if the move, or a later save, sends `custom_fields`. Until then it stays stored, and is not served below editor |
| A private field the new type doesn't define, or a key neither type defines | Dropped |

A value sent in the same request is stored under the new type. A held working
copy is treated the same way. The dropped values stay in version history, and
restoring a version from before the move leaves them out again.

An entry with a place in the content tree keeps its type (#4028), because a
parent has to be of its children's type. The request is refused, with an error on
`type_definition_id`, while the entry has:

- **A parent**, live or in the trash. In the editor, move the entry to the top
  level, then change its type.
- **Documents beneath it**, live or in the trash. Move the live ones out in the
  editor. A document in the trash can't be moved: an admin restores it and then
  moves it, or [deletes it permanently](trash.md#delete-permanently). The error doesn't say how many
  there are or what they are called, as you may not be allowed to read them.

Entries moved to another type before this check may still sit under a parent of
another type. They can be edited, and moved to the top level or under a parent of
their own type, but nothing can be placed beneath them until then.

An editor with a `field_grants` list for either type needs
`type_definition_id`, and every other field the request changes, in both
types' lists ([granular-rbac.md](granular-rbac.md) → "per-field write grants").
Without it the update is refused and nothing is written.

### Patterns follow a rename

Renaming a top-level field also changes the patterns and the other fields that
name it. Renaming `town` to `city` changes:

| Where | Before | After |
| --- | --- | --- |
| Slug, path alias, SEO title and SEO description patterns of a dynamic type (#3902) | `[field:town]`, `[field:town.label]` | `[field:city]`, `[field:city.label]` |
| Title template of a dynamic type (#3902) | `{{ field.town }}`, `{{ town }}` | `{{ field.city }}`, `{{ city }}` |
| Formulas of the same type's computed fields (#4027) | `{{ upcase(town) }}` | `{{ upcase(city) }}` |
| **Field to copy**, where another field of the same type defaults to a copy (#4027) | `town` | `city` |
| Conditions on the field in the [selection](#limit-what-can-be-picked) of any reference field on the site (#4027) | `"fields": {"town": "Bath"}` | `"fields": {"city": "Bath"}` |

The last three rows apply to dynamic and compiled types alike.

Only whole names match, so `[field:town2]` stays. Patterns and formulas give
what they gave before, so no slug, path alias, title or computed value is
regenerated.

- **A pattern or formula that gets too long refuses the rename.** A longer name
  can push it past its length limit (2,000 characters for a formula). Nothing is
  changed. The error on the name says which pattern, or which field's formula:
  shorten it, or choose a shorter name.
- **A compiled type's patterns are code.** A rename can't edit the
  `use KilnCMS.CMS.Content` line. Change it yourself, in the release that goes
  with the rename; until then the old token expands to nothing.
- **Safety fields don't follow.** If the field is ticked by name under
  **Content model → Safety fields**, tick it again after the rename.
- **Copying a private field.** A public field's copied default doesn't follow
  onto a private field.
- **Earlier renames aren't repaired.** If a field was renamed before the release
  that moves a reference, correct that reference by hand.

**Forms that were open during the rename.** A form opened before the rename
still shows the old name. Kiln refuses to save it, and closes it, if you:

- edited a pattern, formula, copied default or selection that already named the
  field; or
- renamed the same field again.

The page says *Someone else changed this content type while you were editing it,
so nothing was changed. Open it again to see how it is now.* (on the Fields page,
*this field*). You get the same message if another admin changed the setting you
edited. An edit that still names the old field can show an error on that
setting instead, saying the field doesn't exist. So does any save of an old form
for a field that copies the renamed one. In each case, open the form again.

Other edits, such as the label, still save and keep the new name.

**What this doesn't catch:** an old form in which you name the old field for the
first time, for example in a formula that didn't use it before. It can save, and
the old name then reads as empty. Correct it by hand.

**From code**, `CMS.update_type_definition/3` and `CMS.update_field_definition/3`
return `Ash.Error.Changes.StaleRecord` when the struct you pass is out of date in
one of these settings and the call changes that setting. Read the record again
and retry:

| Function | Settings compared |
| --- | --- |
| `update_type_definition` | `slug_pattern`, `alias_pattern`, `title_template`, `seo_title_pattern`, `seo_description_pattern` |
| `update_field_definition` | `name`, `compute`, `default_field`, `selection` |

### What a save meets while a field changes

Renaming a custom field, deleting it, switching it between one value and a list,
or [changing its type](#change-the-type-of-a-field) rewrites every record that
holds a value for it. A write that arrives while that runs ends in one of these
ways (#3875, #3876):

| The write | What happens |
| --- | --- |
| Changes a record that already has a value for the field | It waits for the field change if that has reached the record, and is then refused as changed elsewhere. If it got there first, its value is moved with the rest. |
| Gives the field its **first** value on a record, or changes a group, a flexible field or a reference with link fields | It waits for the field change, and is then refused as changed elsewhere. The value is not carried over to the new name. If it got there first, its value is moved with the rest. |
| Creates a record with a value for the field | The same, but the error is on `custom_fields`: *The fields of this content type were changed while you were saving. Save again.* |
| Publishes, unpublishes or archives | The field change does not refuse it. It goes through, with the record's values as the field change left them. A computed value or a default the record didn't have yet may be left out; the next save fills it in. |
| Restores a version that brings a value back, writes several records at once, or runs inside a transaction its caller opened | If it introduces a value for the field, it is refused at once, without waiting. |

A save that brings a value in waits at most ten seconds. That covers the whole
wait, however many of its fields are being changed, and past it the save is
refused the same way. A save that brings none in, such as a title edit, takes no
such lock and runs no extra query; it can still wait for a record the field
change is rewriting. An editor's save waits there until the change is done, which
can take minutes for a change of type. An API update fails after 15 seconds. Send
either again afterwards.

**In the editor** a refused save shows the *changed elsewhere* message and keeps
your text ([working copy](working-copy.md#when-the-live-page-changes-under-a-draft)).
A new draft that can't be created, because its type has a default for that
field, shows *Couldn't create the draft. Try again.*
**Over the API** read the record and the fields again, then resend under the new
name ([json-api.md](json-api.md#concurrency-etag-and-if-match)).

**In overlay code**, an update comes back as `Ash.Error.Changes.StaleRecord` and
a create as `Ash.Error.Changes.InvalidAttribute` on `:custom_fields`. Two things
to know:

- A transaction that renames, reshapes, retypes or deletes several fields must call
  `KilnCMS.CMS.FieldValueLock.lock_fields/2` with all of them before its first
  write, or it can deadlock with a save or another field change. It returns
  `:ok`, or `{:error, message}` after ten seconds in all (`timeout:` in
  milliseconds changes that). The transaction can't be used after an error, so
  roll it back. `KilnCMS.CMS.JoinGraduation.retire/2` is an example.
- An action of your own that builds `custom_fields` with
  `KilnCMS.CMS.Changes.ApplyCustomFields` needs
  `change KilnCMS.CMS.Changes.GuardNewFieldValues` after it.

Why it refuses instead of moving the value is in
[ADR 0120](decisions/0120-a-save-that-gives-a-custom-field-its-first-value-shares-a-lock-with-that-fields-rename-and-is-refused-not-moved.md).

### Name a field like a built-in column

A field may share its machine name with a built-in column of its type
(`title`, `slug`, `tags`, a dynamic type's `type_name`). It saves and edits
like any other field, but on the API's index routes `filter[title]` and
`sort=title` always mean the built-in column, so this field is reached only as
`custom_filter[title]` and `custom_sort=title`
([Naming a custom field like a column](json-api.md#naming-a-custom-field-like-a-column)).
The field editor tells you before you save. You need the admin role.

1. Open `/editor/fields`. Under **Add a field**, tick a content type under
   **Content types**, here **Page**.
2. Type `title` in **Machine name** (or a **Label** that fills it in, such
   as `Title`). A warning appears under the box: *“title” is also a built-in
   field of Page. In the API, filter[title] means the built-in one: use
   custom_filter[title] and custom_sort=title for this field.* With several
   types ticked it names each type where the name is a built-in.
3. Change the machine name to make the warning go away, or keep it and click
   **Add field**. The warning never blocks the save.

The check is the one the API uses to decide what `filter[...]` means
(`KilnCMSWeb.CustomFieldAliases.builtin_filter_name?/2`): a public attribute,
calculation, aggregate or relationship of the type, or `and`, `or`, `not`. Every
dynamic type is checked against the shared entry columns
(`KilnCMS.CMS.Entry`). The warning shows on the **Add a field** form, for a
value field and for a relationship's machine name; editing an existing field
does not show it.

A request for such a field, and the column it would otherwise hit:

```
GET /api/json/pages?custom_filter[title][eq]=Spring&custom_sort=title   # the custom field
GET /api/json/pages?filter[title]=Spring&sort=title                     # the built-in column
```

### Show custom fields on the content list

Editors and admins can put a few custom fields on each row of the content list
(`/editor`), so a catalogue can be scanned without opening every record. The
choice is personal: it is stored on your own user, per site and per content
type, and does not change what anyone else sees.

1. Open **Content** (`/editor`) and, in the type filter ("Filter by type"),
   choose one content type. On a site with several types, "All types" shows
   the hint *Choose a content type to show its fields as columns.* instead,
   because field names can repeat across types. A site with one authorable
   type needs no choice.
2. In the list's header bar (beside the select-all box and count), click
   **Columns**. A panel opens listing the type's fields. If the button is
   missing, the type has no field that can be shown.
3. Tick the fields you want. The panel says *Show fields on each row. Pick up
   to 6; the first 4 show.* The list reloads at once and each row gains a
   strip of `label value` pairs under its date line. Once six are ticked, the
   unticked boxes are disabled.
4. Untick a field to remove it. Your choice is remembered for this site and
   type the next time you open the list, and is not in the URL or in saved
   views.

"First 4" means the first four in the panel's order (the field order of the
type), not the order you ticked them in. Ticks beyond four are kept but not
shown.

Fields offered: string, text, integer, float, boolean, date, datetime, url,
select, reference, user, media, email, telephone, color, slug and time, and a
plugin field type whose `graphql_kind/1` is `:int`, `:float`, `:boolean`,
`:date`, `:string` or `:datetime` (since #3412). A **list** of one of those is
offered too (#2679): a list of phrases, numbers, dates, links and the other
scalar lists, a select holding several terms, and a user field holding
several people. Groups, flexible content, geolocation, JSON, ranges,
key/value pairs, links, addresses, business hours, date ranges, recurrence,
computed fields, galleries and lists of references are not offered. Private fields are
offered, as editors already see them in the content editor, except one a read
grant hides from you.

What a cell shows:

| Field | Cell |
| --- | --- |
| reference | the target's current title as you can read it, or "Unavailable" (the title saved in the field is never shown) |
| user | the person's name; "Unnamed user" without one; never the email; "Unavailable" for someone no longer on the site |
| select | the option's label |
| boolean | Yes / No |
| media | alt text, else the file name |
| a list | its items, each shown as above, joined by `, ` (`mint, sage`; `Ana, Unavailable`) |
| empty | a dash (also for an empty list) |

Long values are cut at 80 characters, so a long list ends in `…`.

**What can go wrong.** *Your choice could not be saved.* means the write was
refused (for example the field was deleted or made unavailable since the panel
loaded); reload the list and pick again. A remembered field that has since been
deleted, or made something the picker does not offer, drops out silently.

For code: the choice is `User.content_list_columns`, a nullable map
`%{org_id => %{type => [field name]}}`, written by
`KilnCMS.Accounts.set_content_list_columns(user, org_id, type, names, actor: user)`
(self only). Names are checked against the site's field definitions, at most 6
per type, and merged into the stored map under a row lock. Which definitions
may be offered is decided by `KilnCMS.CMS.ListFields.readable_fields/4`; cell
text comes from `KilnCMSWeb.EditorLive.FieldCells`.

### Built-in format types

Six field types check and tidy a value so a malformed one cannot be saved.
Pick them in the fields admin like any other type; the editor, the API and an
import all run the same check, and the stored value is the tidied one.

| Type | Editor input | Stored as | Notes |
| --- | --- | --- | --- |
| `:email` | email input | `Ada@example.com` (domain lowercased, local part keeps its case) | Shape check only: one `@`, a dotted domain, at most 254 characters. It cannot tell whether the mailbox exists. |
| `:telephone` | telephone input | E.164, `+442079460958` | A format check only: spaces, dashes, dots and brackets are stripped and a leading `00` becomes `+`; what is left must be `+`, a non-zero digit and 6 to 14 more digits. Kiln has no numbering-plan data, so a real number cannot be told from a plausible one. A domestic number (`020 7946 0958`) or one with an extension is refused: include the country code. |
| `:color` | text input with a pattern | lowercase `#rrggbb` (`#F80` becomes `#ff8800`) | Named colours, `rgb()` and alpha are refused. An admin can limit it to a palette (see [Constrain the values of a field](#constrain-the-values-of-a-field)). It is a text input, not `type="color"`, because a colour picker cannot be empty and would fill every optional colour field with `#000000` on save. |
| `:slug` | text input with a pattern | `cafe-menu` | Typed text is slugified (`Café Menu!` becomes `cafe-menu`), at most 128 characters; input with nothing left is refused. Not filled from another field: to derive a slug, use a `:computed` field. Can be made unique (see [Constrain the values of a field](#constrain-the-values-of-a-field)); values are compared once tidied, so `Hello World` and `hello-world` collide. |
| `:time` | time input | `"09:30"` (24-hour, zero-padded, no date or zone) | Accepts `H:MM`, `HH:MM`, `HH:MM:SS`; seconds are dropped. |
| `:json` | monospace textarea, pretty-printed | the object or array itself | See below. An admin can attach a JSON Schema (see [Constrain the values of a field](#constrain-the-values-of-a-field)). |

In the API, `:email`, `:telephone`, `:color`, `:slug` and `:time` are strings;
`:json` is the generic JSON value. The schema export describes the formats
(`format: "email"` or a `pattern`).

**The refusal is in the editor's language.** In the console, what a built-in
type says about a value it refuses follows the console language (English,
Spanish or French): *must be a hex colour such as #ff8800* reads *doit être une
couleur hexadécimale comme #ff8800* in French. That covers all 15 built-in
`Kiln.FieldType`s: the six above, geolocation, computed, date range,
recurrence, range, key/value, link, address and business hours. This guide quotes the English.
The APIs answer in the request's language, which is English by default
([json-api.md](json-api.md#language-of-a-refusal)). A plugin type's message is
shown as its `cast/2` returned it.

**JSON fields.** The value must be an object or an array (a bare number or
string is refused). Limits: 256 KB of input text, 64 KB once re-encoded, 32
levels deep and 5,000 values; a string or key containing a NUL character is
refused (Postgres `jsonb` cannot store it). Filtering answers only "Empty or
not" (`custom_filter` with `null`; any other operator is refused with *custom
field "x" (json) only supports null*), a JSON field cannot be sorted (the
refusal reads *is not sortable*), and it is not in the Columns picker. If an
admin flags it **searchable**, the strings and numbers nested in the value are
indexed (not the keys), so flag only a field whose contents are prose worth
finding.

**Names are reserved.** `email`, `telephone`, `color`, `slug`, `time`,
`json`, `range`, `key_value`, `link`, `address` and `business_hours` can no longer be used for a type an overlay or plugin registers; rename
it (`mix kiln.plugins.doctor` fails otherwise). A stored field definition
that already used one of these names as its `field_type` is now cast by the
built-in type: values that do not pass its check are refused on the next save.

### Range and key-value and link fields

Three more built-in types hold a small structured value. Each is stored as
JSON, checked identically in the editor, the API and imports, and served
through GraphQL as the generic JSON value. Pick them in `/editor/fields` (an
admin task) like any type; the editor shows the inputs below.

| Type | Editor input | Stored as |
| --- | --- | --- |
| `:range` | two text inputs, "From" and "To" | `{"min": 10, "max": 20}` or `{"min": "2026-01-31", "max": "2026-12-31"}` |
| `:key_value` | textarea, one `key=value` per line | `[{"key": "Weight", "value": "2 kg"}]` |
| `:link` | "Address", "Label", an "Opens in" select (Default / Same tab / New tab) and "Rel" | `{"url": "https://example.com", "label": "Source", "target": "_blank", "rel": "noopener noreferrer"}` |

**Range.** Both bounds are numbers or both are `YYYY-MM-DD` dates (the kind is
read from the values). At least one bound is needed, so a half-open range such
as `{"min": 18}` is valid; with both, `min` may not exceed `max`. A numeric
string becomes a number; `NaN`, `Infinity`, date-times and numbers beyond
±9,007,199,254,740,991 are refused. A range is never indexed for search, even
if flagged `searchable`. The exported JSON schema (`GET /api/schema`) states
the same rule: beside the merged `min`/`max` object, an `anyOf` allows two
number bounds, two date bounds (each with at least one bound present) or
`null`, so a validator refuses a mixed or empty range as a save does. The
generated TypeScript types it as `{ max?: number; min?: number } | { max?:
string; min?: string } | null`; the Swift and Kotlin models keep one struct
whose bounds are any JSON value.

**Key/value.** Order is kept, which is why the value is a list of pairs and not
an object. Split at the first `=`, so a value may contain `=`; blank lines are
skipped. Limits: 100 pairs, a key of 1 to 100 characters, a value of up to
1,000, 64 KB in all. Keys are unique (case-sensitive), single-line, and may not
contain `=`. An API client may send a list of `{key, value}` maps, or a plain
map, which is stored sorted by key. A `searchable` flag indexes the values, not
the keys.

**Link.** The address (at most 2,048 bytes) is stored only if it passes
`KilnCMS.HTMLSanitizer.safe_href/1` unchanged, the policy rich-text links use:
`http(s)`, `mailto:`, a relative path (`/about`) or a `#fragment`. `javascript:`,
`data:`, `tel:` (use a `:telephone` field) and protocol-relative `//host`
addresses are refused rather than stored. The label is up to 200 characters.
`target` is `_blank` or `_self`; `rel` takes any of `noopener`, `noreferrer`,
`nofollow`, `sponsored`, `ugc`, `external`, and a `_blank` target always adds
`noopener noreferrer`. A `searchable` flag indexes the label only. This type
has nothing to do with the "link fields" (edge metadata) of a `:reference`
field.

```elixir
KilnCMS.CMS.FieldTypes.Link.cast(
  %{"url" => "https://example.com", "label" => "Source", "target" => "_blank"},
  nil
)
#=> {:ok, %{"url" => "https://example.com", "label" => "Source",
#=>         "target" => "_blank", "rel" => "noopener noreferrer"}}
```

**Lists.** None of the three can be a Columns picker column, be sorted, or be
a condition source for another field. A `custom_filter` answers only "Empty or
not" (`null`); any other operator is refused with *custom field "x" (range)
only supports null*, and a sort with *is not sortable*. `multiple` is cleared
on these types, and validation constraints (min, max, pattern, unique) are
refused.

**What can go wrong.** *needs a minimum, a maximum, or both* (an empty range);
*bounds must both be numbers or both be dates (YYYY-MM-DD)*; *the minimum must
not be greater than the maximum*; *each line must be key=value*; *every value
needs a key*; *has a repeated key (x)*; *a key may not contain "="*; *address
must be an http(s) URL, a mailto: address, a /path or a #fragment*; *rel must be
one or more of: noopener, noreferrer, nofollow, sponsored, ugc, external*.

### Address fields

An `:address` field holds one postal address as a single object, checked the
same way in the editor, the API and imports, and served through GraphQL as the
generic JSON value. Pick **Address** as the field type in `/editor/fields`
(an admin task). The editor shows a **Country** select (*Select a country*,
then every ISO 3166-1 country), then
**Address line 1**, **Address line 2**, **City or town**, **State, province or
region** and **Postal code**.

```json
{
  "country": "GB",
  "address_line1": "10 Downing Street",
  "locality": "London",
  "postal_code": "SW1A 1AA"
}
```

- **Country** is an ISO 3166-1 alpha-2 code, upper-cased (`gb` is stored as
  `GB`); a name such as "United Kingdom" is refused. It is required as soon as
  any other part is filled in. A form where every part is blank is an empty
  field, not an address.
- **Text parts** are trimmed, single-line, and capped (200 characters for each
  line, 100 for the city and the region, 16 for the postal code). Blank parts
  are not stored, and a key other than the six above is refused.
- **Postal code** is upper-cased with its spacing made canonical. For US, CA,
  GB, DE, FR, NL, AU, ES, IT, JP, CH, SE, BR and IN the format is checked too
  (`k1a0b1` is stored as `K1A 0B1`, `1234ab` as `1234 AB`, and a five-digit US
  code with a letter in it is refused). Every other country takes free text, so
  a code is never refused for a country Kiln has no rule for. This is a format
  check, not a lookup: it cannot tell a real postcode from a well-formed one.
- **Labels follow the country (#2995).** Pick a country and the editor
  relabels the parts the way that country does: the US has a **State** and a
  **ZIP code**, the UK a **County**, a **Town or city** and a **Postal code**,
  Japan a **Prefecture**, Ireland an **Eircode**, India a **PIN code**. A part
  the country does not use (no postal code in the United Arab Emirates) is not
  offered, unless the stored address already has one. Until a country is picked
  the neutral labels show.
- **Required parts follow the country, in the editor.** On a `required` field
  the browser will not submit an address missing the parts the country needs
  (the US: line 1, city, state, ZIP code; the UK: line 1, town, postcode). The
  server does not enforce it: the API and imports still accept a country alone
  or any subset of parts, so a format is guidance, not a validation rule.
- **Administrative-area lists (#2996).** For the 62 countries with a known
  list (the US states, Canadian provinces and territories, Japanese
  prefectures, Australian states, Brazilian states, the UK's local
  authorities and more) the area is a **select**, and the address stores its
  **code**: `"CA"`, not `"California"`; `"13"` for Tokyo. Names are English
  (Latin script). The server is lenient: `ca` and `California` both store as
  `CA`, and text that matches nothing (`England`) is kept as typed, so
  existing values, imports and API clients keep working. A value that is not
  in the list stays selectable in the editor, so saving never changes or
  drops it. A country without a list keeps a text box. A `searchable` field
  indexes the stored code, not the name.
- **The dataset and its license.** Labels and required parts come from
  `priv/address/formats.json` and `priv/address/subdivisions.json`, generated by `scripts/address_data/generate.py`
  from [commerceguys/addressing](https://github.com/commerceguys/addressing)
  (MIT license, Copyright (c) 2014-2023 Bojan Zivanovic and contributors),
  whose address data derives from Google's libaddressinput (CC BY 4.0:
  address format data derived from Google's libaddressinput,
  <https://github.com/google/libaddressinput>). Both allow redistribution with
  the notices kept, which `priv/address/NOTICE.md` carries. The generator
  records the commit it read; rerun it against a newer one and review the diff
  to refresh the data. A country the dataset does not list gets the generic
  format (a line and a city, nothing else required). The country list itself is
  the public ISO 3166-1 assignment (English names).
- **Search.** A `searchable` flag indexes the lines, city, region and postal
  code, not the country code.
- **Lists and queries.** Like the other composite types, an address is not a
  Columns picker column and cannot be sorted; a `custom_filter` answers only
  "Empty or not" (`null`). `multiple` is cleared and validation constraints
  are refused.

**In the JSON-LD.** An address beside opening hours becomes the `PostalAddress`
of the place they belong to ([Business hours fields](#business-hours-fields),
"Search engines"). An address with no hours beside it is not in the JSON-LD.

**Not yet:** looking up coordinates for a `:geolocation` field.

**What can go wrong.** *needs a country* (a part is given without one);
*country must be an ISO 3166-1 alpha-2 code (like GB or US)*; *postal code is
not a valid United States postal code* (the country is named); *address line1
must be a single line* (a part is named by its key); *locality is too long (at
most 100)*; *may only have country, address_line1, address_line2, locality,
administrative_area and postal_code* (an unknown key).

### Business hours fields

A `:business_hours` field holds a place's opening hours for the week. Pick
**Business hours** as the field type in `/editor/fields` (an admin task). For
one set of hours per location, use a repeating group instead:

1. Create a field of type **Group** (*Locations*) and choose **Repeating rows**
   under **Holds**.
2. Under **Fields in each row**, click **Add a field** and add a **String** field
   with the machine name `name`. It names each location for search engines.
3. Add a **Business hours** field the same way, and an **Address** if you want one.

The editor shows a row per day with **Opens**, **Closes**, **Break starts** and
**Break ends**, and beside the day what its times come to: *Closed*, *Open*,
*Open all day*, *Closes the next day* or *Check the times*. **Copy Monday to
Tuesday–Friday** and **Copy Monday to every day** fill in the rest of the week,
replacing the times there; they work once Monday has times. The × beside a day
clears it. **Add a break**, under a day that has times, adds a second and a third
break. Below the week are **Special
dates**, then **Time zone**, **By appointment only** and a **Note**.

**Close for a holiday or a few weeks.** Under **Special dates**:

1. Click **Add a date** and pick the date.
2. For more than one day, such as a summer closure, click **Add a last day** and
   pick the last day it applies to. The × beside it makes the entry one day again.
3. Tick **Closed all day**, or fill in the hours that apply instead.

While an entry's last day is blank, the record can't be saved: the editor says
*the last day is blank*, so a closure is never cut short by accident.

**Time zone** is the place's own, such as `Europe/London`. The list suggests
common ones; any IANA name can be typed. Leave it blank when it isn't known.

Above the days, one line reads the week back as it is typed: *Mon–Fri 9–5,
closed Sat–Sun*. The version history shows the same line for a saved value, and
a comparison adds each special date that changed. For hours in a repeating group
or a flexible field it shows only how many special dates there are.

**Fill the week in from text.** When the hours are already written somewhere, an
email or a listing, paste them instead of typing them:

1. Click **Paste opening hours** above the days, and paste the text:
   `Mon-Fri 9-5, Sat 10am-2pm, closed Sunday`. A day per line works too.
2. Click **Fill in the week**. The days that were blank are filled in.
3. If hours are listed under a heading such as *Christmas week*, click **Use as
   the regular week** only when they are this location's normal hours.
4. Read what is listed under the button, and check the times before you save.

The text may be in English, Spanish or French, and may hold day names, lists and
ranges (`Mon, Wed-Fri`), 12- and 24-hour times, hours in parts (`9-12, 1-5`),
breaks (`9-5 (closed 12-1)`), `closed`, `24 hours` and `by appointment only`. The
line above the days can be pasted into another location's field; its special
dates have to be added by hand, as it only counts them.

- **Nothing is guessed.** Text that cannot be read for certain is quoted with the
  reason, and no day named in it is filled in. `9-5` runs from the morning to
  the afternoon, but `9-12`, `1-5` and `6-2` could each be a morning or an
  evening: write `9am-12pm`, `1-5pm` or `18:00-02:00`. In `Mon-Fri 9-5, except
  Wed`, Wednesday is left for you. A day given two different sets of hours, and text with the hours before the
  days (`9-5 Mon-Fri`), are not read.
- **Hours under a heading wait for you.** *Christmas week: Mon-Fri 10-2* is not
  the regular week, and Kiln can't tell such a heading from any other words it
  doesn't know, a business name included. So it fills in nothing under them. It
  shows the heading with its hours and a **Use as the regular week** button. This
  covers a heading on its own line or before the days, and words at the end of a
  line (`Sat 10-2, every other week`). It lasts until the next heading. Hours
  above the heading, and under a plain one such as *Opening hours*, *Horario* or
  *Horaires d'ouverture*, are filled in as usual. A plain heading directly below
  another one, with no hours between them, counts as part of it.
- **Times already there are kept.** A day that has other times is listed with
  both, and **Replace them with the text's** writes over those days only.
- A day the text does not mention is left as it was. Special dates and the note
  are never changed.
- Text longer than 2,000 characters is not read at all. Paste it in parts.

**The stored value:**

```json
{
  "mon_opens": "09:00", "mon_closes": "17:00",
  "mon_break_from": "12:00", "mon_break_to": "13:00",
  "fri_opens": "18:00", "fri_closes": "02:00",
  "by_appointment": true,
  "note": "Ring the bell for the first floor",
  "special": [
    { "date": "2026-12-25", "closed": true, "note": "Christmas Day" },
    { "date": "2026-12-31", "opens": "09:00", "closes": "13:00" },
    { "date": "2027-08-02", "through": "2027-08-15", "closed": true }
  ],
  "time_zone": "Europe/London"
}
```

- **One object.** The keys are `mon` to `sun`, each with `_opens`,
  `_closes`, `_break_from` and `_break_to` (and `_break_2_from` to
  `_break_3_to`), plus `by_appointment`, `note`, `special` and `time_zone`.
  Only what is set is stored: a day with no times is **closed**, and
  `by_appointment` is there only when true. Any other key is refused.
- **Times** are `HH:MM` on a 24-hour clock, in the place's own local time.
- **Time zone.** `time_zone` is an IANA name such as `Europe/London`. It is
  optional and never filled in: without it, the place's time zone is not known,
  so nothing can say whether it is open now. A time zone with no hours is refused.
- **Past midnight.** A closing time earlier than the opening time is on the next
  day (`18:00` to `02:00`). `00:00` closes at midnight, `00:00` to `00:00` is
  open all day, and `24:00` is stored as `00:00`.
- **Up to three breaks a day**, each between opening and closing. They are
  stored in the order they come after opening, with no number left out, whatever
  order they are sent in. Breaks may not overlap, or start the minute another
  ends. A break with neither time is ignored.
- **Special dates.** An entry of `special` is either `closed` or has `opens` and
  `closes`, by the same rules as a weekday and with its own breaks, and it may
  have a note. It replaces that weekday's hours completely. A value holds at most
  60 dates, each once, stored in date order. A date that has passed stays until
  someone removes it.
- **Ranges of dates.** `through` makes an entry a range, such as a summer
  closure: the same hours, or `closed`, on every day from `date` to `through`,
  both included, at most 366 days later. Ranges may not overlap. A single date
  inside a range wins for that day, its first day included. Leave `through` out
  (or send `null`) for a single day; an empty text is refused. **A client that looks
  up a date has to check `through` too**, or it reads the range as one day.
- **Delivery and queries.** Served as JSON by every API (GraphQL's generic JSON
  value). `custom_filter` answers only "Empty or not" (`null`), and the field
  cannot be sorted. A `searchable` flag indexes the note
  and the notes of the special dates.

**Write it over an API.** Send the same object under the field's name. In a
repeating group each row has its own, and a write replaces all the rows, so send
every one:

```bash
curl -X PATCH "https://cms.example.com/api/json/pages/$ID" \
  -H 'content-type: application/vnd.api+json' \
  -H "authorization: Bearer $KILN_API_KEY" \
  -d '{"data": {"type": "page", "id": "'$ID'", "attributes": {"custom_fields": {
        "locations": [
          {"name": "Leeds",
           "address": {"country": "GB", "locality": "Leeds"},
           "hours": {"mon_opens": "09:00", "mon_closes": "17:00",
                     "time_zone": "Europe/London"}},
          {"name": "York",
           "hours": {"sat_opens": "10:00", "sat_closes": "14:00",
                     "time_zone": "Europe/London"}}
        ]}}}}'
```

**Search engines.** Public hours go into the page's JSON-LD, and into the fired
`json_ld` artifact, as a schema.org `Place` with `openingHoursSpecification`. A
record's own hours make a place named by its title. In a repeating group or a
flexible field, each row with hours makes a place named by its text field called
`name`, `title`, `location_name` or `location`; **a row without one is left
out**. An Address field beside the hours becomes the place's `address`. Special
dates are listed until they are over: a page drops one within the hour, a fired
artifact the next time the document is fired. The note and "by appointment only" have no
schema.org equivalent and are not included. Nothing is stated when it would be a
guess: two hours fields side by side, a field hidden by its condition, or a page
that is not public. One document names at most 100 places. The type is `Place` and not `LocalBusiness`, which Google's
business results need, because nothing in the content says it is a business.

**What can go wrong.** *Monday: needs both an opening and a closing time*;
*Monday: a break needs both a start and an end*; *Monday: the break must be
between opening and closing time*; *Monday: opening and closing time must not be
the same*; *Monday: breaks must not overlap or follow on from each other*;
*2026-12-25: needs an opening and a closing time, or to be closed all day*;
*special date 1: needs a date such as 2026-12-25*;
*2026-12-25: is in the special dates twice*; *2026-12-25: the last day must be a
date after it, at most 366 days later*; *2026-12-25: the last day is
blank: add it, or remove it for a single day*; *2026-12-25: overlaps another range of
special dates*; *time zone must be a known name such as Europe/London*; *has a time zone but no
hours: add hours or clear it*; *note is too long (at most 200)*;
*may only have opens, closes and up to three breaks …* (an unknown key). In a row, the message starts with the row it is about: `Hours
(locations[1].hours) Monday: needs both an opening and a closing time`, rows
counted from 0.

**Is it open now?** Once the hours have a time zone, the editor says so under the
week's line: *Open now, until 5 pm*, *Closing soon, at 5 pm*, *On a break,
reopens 1 pm* or *Closed now, opens Mon 9 am*. For your
site, ask `GET /api/content/:type/:slug/open-now` when the page is shown, as a
page or an artifact that says "open now" is wrong as soon as it is cached. See
[Open now](api.md#open-now). Kiln's own pages do not show it.

### Add one special date to many locations

A public holiday usually closes every location. Enter it once instead of opening
each one's hours.

**In one record**, such as a page with a repeating group of locations:

1. Open the record and click **Add a date to several locations** at the top of
   **Custom fields**. The button is there when the record has business hours in
   at least two places you may change: fields, rows or items.
2. Pick the **Date**. Keep **Closed all day** ticked, or untick it and give
   opening and closing times and up to three breaks. A **Note** is optional.
3. Under **Locations**, untick the ones to leave out. Each is called by its
   row's name field, or else by the first line of text in the row.
4. Click **Preview**. The dialog lists what each location would get, which ones
   stay as they are, and every entry that would be overwritten. Nothing has
   changed yet; **Back** returns to the form as you left it.
5. Click **Add the date**. The dialog lists what happened at each location.
6. Save the record. A draft saves by itself moments later, like any other edit;
   a published record waits for **Save**.

**In many records:** tick them in the content list (`/editor`), click **Add a
special date** and fill in the same dialog. The date goes to every location with
business hours in each ticked record, and each record is saved as you. A draft
is changed at once. A published record keeps the date as an unpublished change.
The records stay ticked, so someone who may publish then clicks **Publish
changes** on the same bar to put the date on the site for all of them
([Publish the changes of many records at once](working-copy.md#publish-the-changes-of-many-records-at-once)).
An editor on a site where only admins publish opens each record and chooses
**Publish changes** there. The list's own **Publish** is for drafts and skips
published records.

Locations answer one by one, and the dialog says which were:

| Result | When |
| --- | --- |
| Changed | The date was added, or replaced an entry for the same date. |
| Skipped | It already has the date, holds 60 dates already, or has no business hours. |
| Refused | Your role may not change the field, or the record is a translation and the field is shared from the source language. |

- **A location that already has the date** keeps its own entry. Tick **Replace
  existing entries for this date** to overwrite it, note included.
- **A record that could not be saved** is listed with the reason, and none of
  its locations change: you may not edit it, someone else changed it at that
  moment, or something else in it needs fixing first.

**Undo.** After adding, **Undo** in the dialog puts every location back as it
was: an overwritten entry returns, an added one goes. It is there until you close
the dialog or start on another date. In the content list each record is undone by
a save of its own, as you, and one that someone changed since is left alone and
said so. Press **Undo** again for one that could not be read at that moment. A published record with no other unpublished change has none again. Once
the dialog is closed, restore an earlier version from a record's history.

A location or record that changed between the preview and **Add the date** is
not touched, so nothing is overwritten that the preview did not show.

There is no bulk endpoint in the API. A client sends each record's
`custom_fields` in a `PATCH`, with the new entry in `special`.

### Make a field hold a list of values

A number, date, date-time, time, link, email, phone, colour or slug field can
hold a list instead of one value: the dates an event runs on, the sizes a shoe
comes in. So can a field of a plugin's type when the plugin says the type
takes lists ([Let a plugin field type take a list](#let-a-plugin-field-type-take-a-list)).
You need the admin role to set it up; any editor who may edit the record
fills it in.

1. Open `/editor/fields`. Under **Add a field**, keep **This field holds** on
   **A value**, tick the content types under **Content types**, and fill in
   **Label** (`Event dates`) and **Machine name** (`event_dates`).
2. Choose the **Field type**, here **Date**. A **Holds** choice appears with
   **One value** and **A list**.
3. Choose **A list**. A **How many items** box appears with **Minimum** and
   **Maximum**; fill in either, both or neither (`10` as the maximum).
4. Click **Add field**. Under **Defined fields** the new field carries a
   **list** badge.
5. Open a record of that type in the content editor. The field shows an add
   box under its items.
   - For a number, link, email address, phone number or slug, type a value
     and press Enter. Pasting several lines adds one item per line.
   - For a date, date-time, time or colour, pick or type a value, then press
     Enter or click **Add** beside the box. Picking a date alone adds nothing,
     so a half-picked date is never added. A colour is typed as a hex value
     (`#ff8800`).
   - For a plugin's type, each item is the type's own input (a number box
     with its bounds, say). It adds like a number, by Enter with one item
     per pasted line, unless the input is a date, date-time, time, color,
     month or week picker, which adds like a date.

   Each item appears as its own input, with a count above the list. Edit an
   item in place, remove it with ×, or drag it by its handle to reorder. At
   the **Maximum** the add box is replaced by *At the limit of 10 items.*
6. Save. The record stores the items in screen order. A date or other item
   that is already in the list is not added a second time; numbers may repeat.

The same field through the code interface, and a write to it:

```elixir
CMS.create_field_definition!(%{
  content_type: :post, name: "event_dates", label: "Event dates",
  field_type: :date, multiple: true, max_items: 10
}, actor: admin)

CMS.update_post!(post, %{custom_fields: %{
  "event_dates" => ["2026-03-08", "2026-03-01", "2026-03-08"]
}}, actor: editor).custom_fields["event_dates"]
#=> ["2026-03-08", "2026-03-01"]
```

How a list behaves:

- **Each item is the single field's value.** It is checked and tidied as the
  single field would be: a time `9:30` is stored `09:30`, a colour `#FFF`
  `#ffffff`, an email's domain is lowercased, a date-time `T10:00` becomes
  `T10:00:00`. Numbers are stored as JSON numbers, everything else as a
  string.
- **Repeats.** An integer or float list keeps repeats (`[3, 3, 7]`): a
  quantity may repeat on purpose. Every other list drops an item equal to one
  before it once both are tidied, so `#FFF` after `#ffffff` is dropped. A
  plugin type's list keeps repeats unless the type says otherwise.
- **Shapes a write may send.** A JSON array; a bare value (stored as a
  one-item list); a string item with line breaks (one item per line). Blank
  items drop out, and an empty list clears the field. An object or boolean
  item, or a JSON-encoded list sent as one string (`"[1, 2]"`), is refused.
- **Required and bounds.** **Required** asks for at least one item.
  **Minimum** and **Maximum** count items once the field has any; tightening
  them leaves stored lists alone until the field is next written.
- **Value rules apply per item.** A `min`, `max`, length or `pattern` rule
  ([Constrain the values of a field](#constrain-the-values-of-a-field))
  checks each item. Items the record already stored are not checked again.
  `unique` cannot be set on a list.
- **How an error names an item.** `Scores (scores) item 2 …` is the second
  item counted as the list is stored: from 1, one item per line, with blank
  items and dropped repeats left out. A type error and a value rule count the
  same way: `[3, 3, 11]` on a number list, which keeps repeats, reports
  `item 3 must be at most 10`; on a list that drops repeats, the second `3`
  is not counted.
- **Turning a list on or off.** Choosing **A list** for a field that already
  has values wraps each one in a one-item list. Going back to **One value**
  keeps the first item of each list; the form warns before you save.
- **Changing a list's type.** Changing a list's **Field type** to another type
  that can be a list (a list of strings into a list of dates) converts each item.
  An item the new type can't hold is removed, and the page asks before it does
  that. See [Change the type of a field](#change-the-type-of-a-field).
- **Formulas read every item.** `sum`, `avg`, `min`, `max` and `count`
  take each item of a list; interpolation and the text functions join the
  items with `, `. See [Read a list in a formula](#read-a-list-in-a-formula).
  The fields admin notes when you make a field a list that a formula reads.
- **Conditions.** A **Show when** / **Required when** rule may read a list
  of numbers, dates, date-times or links (the types a rule can read at all).
  **is** then holds when the list contains the value, and **is one of** when
  it contains any of them. **is greater than** / **is less than** are
  refused on a list, which has no single value to order, and making a field
  a list is refused while such a rule reads it.
- **Where it can be.** On a content type or dynamic type only, not on a
  link field or a group sub-field. For a list of composite values (a
  date range with a label), use a repeating `:group`.
- **The content list.** A list field can be a column, its cell joining the
  items; the **Field conditions** offer **Has**, **Doesn't have** and
  **Number of items** for it, and the export writes it as one cell (CSV) or
  an array (JSON). It is never a sort. See
  [Show custom fields on the content list](#show-custom-fields-on-the-content-list).

Reading and filtering it:

- **JSON:API** carries the array as stored under `custom_fields`.
  `custom_filter[event_dates]=2026-03-01` finds records whose list contains
  that date; `has`, `has_all`, `has_none` and `count` work too. Comparing
  items (`gt`, `lt`) and matching text in them are not supported yet, and a
  list is not sortable. See [Lists of values](json-api.md#lists-of-values).
- **GraphQL** serves a `ListValue` of `IntValue`, `DateValue`, … items, and
  `customWhere` takes the item's kind (`int: {eq: 10}`); see
  [headless-graphql-api.md](headless-graphql-api.md#typed-filters-customwhere).
  A plugin type's items take the kind its `graphql_kind/1` names; with none,
  they are `JsonValue`s and only `customFilter` filters the list.
- **The schema export** describes it as an array of the single field's
  schema, with `uniqueItems: true` except on integer and float lists and on
  a plugin type's list that keeps repeats, and `x-kiln-min-items` /
  `x-kiln-max-items` when set:

  ```json
  "event_dates": {
    "type": ["array", "null"],
    "items": {"type": "string", "format": "date"},
    "uniqueItems": true,
    "x-kiln-max-items": 10,
    "description": "The items, in the order the editor arranged them."
  }
  ```

What can go wrong when saving (the field's label and name come first, as
`Event dates (event_dates) …`):

| Message | Meaning |
|---|---|
| `item 2 must be a date (YYYY-MM-DD)` | The second item, counted as the list is stored (from 1, blanks and dropped repeats left out), is not a value of the field's type. The rest of the message is the single field's own. |
| `item 2 must be one value: the field type returned …` | A plugin type's `cast/2` turned the second item into something other than one string or number. The plugin's bug; nothing is stored until it is fixed. |
| `must be a list of values (got …)` | An item is an object, a boolean or another list. |
| `holds a JSON-encoded list — send the items as a list instead` | A string such as `"[1, 2]"` was sent; send `[1, 2]`. |
| `needs at least 2 items (has 1)` / `can have at most 10 items (has 11)` | Outside **Minimum** / **Maximum**. |
| `item 2 must be at most 10` | A value rule (here `max`) failed for the second item, counted the same way. |
| `can't compare … with greater/less than: it holds a list` | In the fields admin: a **Show when** / **Required when** rule orders on a list field, or the field is being made a list while one does. |

### Let a person field hold several people

A **User** field (a person on the site) can name several people instead of one: the
reviewers of a page, the owners of a product. You need the admin role to set
it up; any editor who may edit the record and see the field fills it in.

1. Open `/editor/fields`. Under **Add a field**, choose **User** as the
   **Field type**, tick the content types, and fill in
   **Label** (`Reviewers`) and **Machine name** (`reviewers`). The form says
   the field is always private.
2. Under **Holds**, choose **Several people**. A **How many people** box
   appears with **Minimum** and **Maximum**; fill in either, both or neither.
3. Click **Add field**.
4. Open a record of that type. The field lists one row per person, marked
   *private*, with an **Add a person…** select under the rows. Pick someone
   to add them; the select offers only the site's people who are not
   already listed. Remove a person with ×, or drag a row by its handle to
   reorder.
5. Save. The record stores the people's account ids in screen order.

The same field through the code interface:

```elixir
CMS.create_field_definition!(%{
  content_type: :page, name: "reviewers", label: "Reviewers",
  field_type: :user, multiple: true, max_items: 3
}, actor: admin)

CMS.update_page!(page, %{custom_fields: %{
  "reviewers" => [ana.id, ben.id, ana.id]
}}, actor: editor).custom_fields["reviewers"]
#=> [ana.id, ben.id]
```

How it behaves:

- **Each person the write adds must be on the site**: an admin, or a member
  with any role, as for a single person field. The first one who is not is
  named by position: `item 2 must be a person on this site (they may have been
  removed from it, or their account erased)`.
- **Someone who has left stays.** A person the field already held is kept
  when they leave the site or their account is erased: saving the record
  without touching the field does not fail. The editor and the content list
  show them as *Unavailable*, never their old name. Remove them with × to
  drop them; adding them back is refused, as for anyone not on the site.
- **Repeats are dropped.** A person named twice is kept once, where they
  first appear.
- **Bounds and Required** work as on any list: **Required** asks for at
  least one person, **Minimum** and **Maximum** count them.
- **Turning it on or off.** Choosing **Several people** for a field that
  already holds one person makes each value a one-person list. Going back
  to **One person** keeps the first person of each list; the form warns
  before you save.
- **Always private.** The list is left out of every delivery and every read
  below editor, as a single person field is. Under a read restriction
  (`field_read_grants`) an editor neither sees nor filters it.

Filtering by it, as an editor or admin:
`custom_filter[reviewers][has]=<id>` finds records listing that person;
`has_all`, `has_none` and `count` work as on any list
([Make a field hold a list of values](#make-a-field-hold-a-list-of-values)).
Anyone who may not see the field gets the error for an unknown field, so a
value cannot be probed. The list is not sortable.

In the content list you pick the person by name instead of sending an id:
see "Filter by a person" under
[Filter and sort the content list by custom fields](#filter-and-sort-the-content-list-by-custom-fields).

### Filter and sort the content list by custom fields

With one content type listed, editors and admins can narrow the content list
(`/editor`) by that type's custom fields ("price at least 10", "colour is red")
and order it by one of them. Both live in the URL, so a link or a saved view
carries them, and "Load more" keeps them.

1. Open **Content** (`/editor`) and choose one content type in "Filter by
   type". With "All types" on a site with several types, the filter panel says
   *Choose a content type to filter by its fields.* instead, because field
   names can repeat across types. A site with one authorable type needs no
   choice.
2. Click **More filters**. Under **Field conditions** pick a **Field**, a
   **Condition** and a **Value**, then click **Add condition**. The list
   narrows at once, a chip such as `Price ≥ 10` joins the others above the
   list, and the count updates. For a person field the **Value** is a search
   box over the site's people (see "Filter by a person" below).
3. Add up to four conditions. Adding the same field and condition again
   replaces the earlier one; two conditions on one field with different
   operators (a range: "At least" and "At most") both count.
4. Click a chip to remove its condition.
5. To order by a field, open **Sort by** and pick an entry from the **Field**
   group, such as *Field: Price (↑)* or *Field: Price (↓)*. A single-valued
   reference or media field reads *Field: Mentor by current title (↑)* or
   *Field: Photo by current filename (↑)*. Rows with no value in that field
   come last in both directions.
6. To keep the result, use **Save view**; opening the view restores the
   conditions and the sort.

Changing the content type clears the conditions and the field sort: a field
of the same name on another type is a different field.

What each field type offers (the **Condition** menu):

| Field | Conditions |
| --- | --- |
| string, url | Is, Contains, Empty or not |
| text | Contains, Empty or not |
| integer, float | Is, Greater than, At least, Less than, At most, Empty or not |
| boolean | Is (Yes / No), Empty or not |
| date | Is, From, Until, Empty or not |
| datetime | From, Until, Empty or not (whole days, both ends included) |
| select | Is (one of its options), Empty or not |
| reference, media | Is (the target's id, a UUID), Empty or not |
| user | Is (a person picked from the site's people), Empty or not |
| email, telephone, slug | Is, Contains, Empty or not |
| color | Is, Empty or not |
| time | Is, From, Until, Empty or not |
| a list (#2679) | Has, Doesn't have, Number of items, Empty or not |
| a list of date-times | Number of items, Empty or not |
| plugin type, by its `graphql_kind/1` | `:int` as integer, `:float` as float, `:boolean` as boolean, `:date` as date, `:string` and `:datetime` as string |

A plugin field (#3412) is offered as the core type its `graphql_kind/1`
(see "Plugins (D18)" below) maps to.
A `:datetime` plugin field is matched as text, because its spelling is the
plugin's own, so "Contains" `2026-03` finds a value in March 2026. The value
you type is checked as that core type (an `:int` field refuses `ten`); the
comparison itself is the API's `custom_filter`, so `9` is below `10`. A plugin
type with no `graphql_kind/1`, one that answers `:json`, or one whose
`graphql_kind/1` raises, is not offered.

On a list, **Has** keeps the rows whose list holds the value, **Doesn't
have** the rows whose list does not hold it (a row with no list included),
and **Number of items** the rows holding exactly that many items (a whole
number; a row with no list holds 0). The value is checked as one item of the
list: a list of terms offers its options, a number list takes a number, a
list of people takes a person picked from the site's people. A list of
date-times has no
**Has**, since the list asks by whole days and each item is one instant. A
chip reads `Herbs has sage` or `Herbs item count = 2`.

**Filter by a person.** For a person field (a **User** field, holding one
person or several) you choose the value from the site's people; you do not
type an id. A reference or media field still takes its target's id (a UUID).
Starting from the content list with one type chosen and **More filters**
open:

1. Under **Field conditions**, pick the person field in **Field**, and in
   **Condition** pick **Is** (for a field holding several people: **Has** or
   **Doesn't have**). **Value** becomes a search box reading *Search by name,
   or a full email address*. **Number of items** keeps its number box and
   **Empty or not** its menu.
2. Click the box. A list opens with the site's people in name order: every
   admin and every member of the site, whatever their role. It shows 20 at a
   time; a last line such as *7 more — keep typing* counts the rest.
3. Type part of a name. The list narrows as you type, whatever the case.
   *No one matches* means nobody on the site fits.
4. Click a person, or press Down or Up to move through the list and Enter to
   choose. The list closes and the box holds the person's name. Escape, Tab
   or a click elsewhere closes the list without choosing.
5. Click **Add condition**, or press Enter in the box. The list narrows and
   a chip such as `Owner is Alex Kim` appears (`Reviewers has Alex Kim`,
   `Reviewers doesn't have Alex Kim` for several people).

What the list of people shows, and why:

- **A name, or an email for someone without one.** A person who has set no
  name is listed by their email address, as in the person field of the
  content editor, and is found by any part of it. The email of a person who
  has a name is never shown.
- **A person with a name is found by email only when you type their whole
  address.** Part of an address finds nobody, so the box cannot be used to
  work out a colleague's address a few characters at a time.
- **People who share a name** each get the first characters of their account
  id after it, `Alex Kim (a3f9)`, at least four and as many as it takes to
  tell them apart. The chip carries the same ending, and keeps it whole when
  a long name is cut to fit.
- **Typing again after choosing drops the choice.** Only a pick sets the
  value, so text you typed yourself is never sent as a person.
- **The people are read again each time the list loads.** Someone who joined
  or left the site is offered, or not, from the next load on.
- **Someone who is not on the site cannot be picked**, including a person
  who left it and whose id records still hold. A link or a saved view can
  still name them (see `cf` below): the condition filters as before and its
  chip reads `Owner is Unknown person`. The chip says the same for an id
  that never existed and for an account on another site, so it tells you
  nothing about who is behind an id. (A column of the same field shows
  *Unavailable* for such a person.)
- Under a read restriction (`field_read_grants`) that hides the field from
  you, the field is not in the **Field** menu at all, as for any other
  condition.

"Contains" is a case-insensitive substring match; `%` and `_` in the value
mean themselves. "Empty or not" asks *Empty* or *Has a value*. A value is at most
100 characters; longer is refused.

Only single-valued string, text, integer, float, boolean, date, datetime, url,
select, email, telephone, color, slug, time, reference and media fields, and
single-valued plugin fields offered as one of those, can be sorted by; the **Field** group lists just those. A reference or media field
orders by its target's *current* title (a media item's current filename), as
the API's `custom_sort` does, and a target you cannot read sorts with the
empty ones. Its menu entry says "by current title" (or "by current filename")
because the order follows the target as it is now, not the title or filename
saved in the field when it was last written. A reference column shows the
current title too, but a media column shows the alt text, else the file name
saved in the field, so a list sorted by a media field may not look
alphabetical.
Fields the Columns picker does not offer
(groups, flexible content, geolocation, JSON, ranges, key/value pairs, links,
addresses, business hours, date ranges, recurrence, computed fields, galleries and lists of
references) cannot be filtered either. A value typed into a condition on an email,
telephone, color, slug or time field is cleaned the way the field cleans what
an editor saves (a colour's case, a time's padding), so `#FF8800` finds
`#ff8800`; "Contains" is matched as typed.
Private fields are offered, because editors already see them in the content
editor; the list is editor-only, and a person without read access to a field
cannot filter or sort by it (a link naming it simply ignores that condition).

**The count.** With field conditions, the header reads *1000+ items* once more
than 1000 records match, rather than an exact figure: a field condition scans
the site's records of that type, and the count stops early. Without conditions
the count is exact, and a field sort alone does not change it.

**Saved views.** A view stores its conditions, and a view can name things
that later go away. When a view names something the list no longer has, the
list applies what still exists and leaves the rest out, and says so rather
than narrowing less than the view was saved to without a word. A view has
lost something when it names:

- a field condition or field sort whose field has since been deleted, made
  private to you, or retyped so a stored value no longer fits;
- a locale no longer configured;
- a content type that is gone;
- a sort or consent kind the list no longer offers.

Such a view shows a warning icon on its pill. Hover it to see which kind of
loss: *This view names a field that no longer applies.* for a field, *This
view names something that no longer exists.* for anything else. Opening the
view says so once, at the top of the list:

| The view lost | Message |
| --- | --- |
| a field condition or field sort | *The view “…” named a field that no longer applies, so that condition was left out.* |
| anything else in the list above | *The view “…” named something that no longer exists, so it was left out.* |
| both | *The view “…” named a field that no longer applies and something else that no longer exists, so both were left out.* |

The remaining conditions still apply. A deleted category or tag is not a
loss: the view keeps its id, its chip reads *Category: a deleted category*
(or *Tag: a deleted tag*), and it matches as before.

The message shows only when you open that view from its pill, not on other
lists that happen to show the same rows. Such a view's link keeps what it was
saved with, so it is marked as the current view (and, if you may change it,
its **Rename** / **Delete view** bar appears) only when you opened it by its
own link, even if another view, or the plain list, would match what is left
of it. Opening the plain list, or filtering by hand to the conditions it
still has, does not show its message or its bar.

To keep what is left of a view that lost something:

1. Click the view's pill (the one with the warning icon). The list applies
   what still exists, and the message above appears.
2. Click **Save view**. Unlike for other views, it is offered while this view
   is current; its tooltip reads *Save the corrected filters as a new view*.
   If nothing is left of the view (no filter, condition or sort beyond the
   defaults), there is nothing to save and **Save view** is not offered.
3. Enter a **View name** and click **Save view**. *Saved the view “…”.*
   appears, a new pill joins the view bar, and the list moves to it: the new
   view is now the current one, with no warning icon.
4. The original view is unchanged and still carries its warning. To tidy
   up, open it and use **Rename** or **Delete view** in its bar. That bar
   appears only on a view you may change: your own private view, or any view
   if you are an admin. Editors cannot change a shared view.

**What can go wrong.** When you click a download in the list, a refusal sends you back
to the list (with the same filters, except what the refusal was about) and shows the
message at the top. A script, or anything that does not ask for HTML, gets the status
code below with a JSON body `{error, message}`; a person without an editor account gets
the JSON 403 either way.

- *That field filter is not valid here.* The field, condition or value is not
  one the type offers (for example text typed into a number, or a select value
  that is not an option). For a person field: the person you picked was
  removed from the site after the list loaded. The box stops offering them;
  pick someone else.
- *Pick a person from the list* (shown by the browser on the **Value** box
  of a person field, not at the top of the page). The box holds text that is
  not a choice from the list, or nothing. Choose a person; the condition is
  not sent until you do.
- *A list holds at most 4 field filters, and they must fit a saved view.* Remove
  a chip first, or shorten a long value.
- *The field filter or sort could no longer be applied, so it was cleared.* The
  field was deleted or changed while the list was open; the list reloads
  without field conditions.

For code and links: two URL parameters carry the state.

| Parameter | Value |
| --- | --- |
| `cf` | up to four conditions, `field:op:value` joined by `;`, field and value URL-encoded, in order by field then op |
| `sort` | `field:<name>` (ascending) or `-field:<name>` (descending) |

```
type=product&cf=color:eq:red;price:gte:10&sort=-field:price
```

(Shown decoded; in the address bar the browser percent-encodes `:` and `;`.
Inside a field name or value a `:` or `;` is itself percent-encoded, so the
separators are unambiguous.) The ops are `eq`, `contains`,
`gt`, `gte`, `lt`, `lte` and `null` (value `true` for empty, `false` for has a
value), and on a list `has`, `has_none`, `count` and `null`
(`cf=herbs:has:sage;herbs:count:2`); `datetime` takes a date (`2026-11-01`). `cf` is stored in saved views
too, with a 600-character limit instead of 200. **This format is a URL and
saved-view contract**: stored views hold it, so changing it later has to keep
reading the old form. Anything that is not valid for the single
type in play (unknown or private field, an op the type does not offer, a value
that does not cast, more than four conditions) reads as absent, never an error.

For a `:user` field the value is the person's account id, with `eq` on a
single person and `has` / `has_none` on several:

```
type=page&cf=owner:eq:6f1c2a0e-8f0b-4c53-9a55-0d0a4d6b3c11
```

A URL or a saved view accepts any id in UUID form, on the site or not, so
links and views saved before the picker existed keep working. Only the
add-a-condition form checks that the person is on the site, and it refuses
any other id with *That field filter is not valid here.* An id that is not
one of the site's people filters by that id all the same, and its chip
reads `Unknown person`.

Parsing and encoding are in `KilnCMSWeb.EditorLive.Filters`
(`conditions/1`, `field_sort/1`, `add_condition/5`, `dropped_conditions/2`).
`KilnCMS.CMS.ListFieldQuery.arguments/3` is the only place that turns the list's
conditions into the read arguments `custom_filter` / `custom_sort` of
`CustomFieldQuery` (see [JSON:API](json-api.md)); `ContentTypes.list!/2` and
`count!/2` pass them through the `arguments:` option, and `count!/2` accepts a
`limit` in `query:` to bound a count.

The person picker is `KilnCMSWeb.EditorLive.PersonFilter`: `roster/2` reads
the site's people (the same accounts the content editor's person input
offers, through `KilnCMSWeb.ContentEditor.Shared.site_roster/2`, keeping
only each one's id, name and email), `search/2` matches them, and `label/2`
and `chip_label/3` name an id. The read happens only when the listed type
has a `:user` field the list can filter and you can read. The query side is
unchanged: a condition still reaches `custom_filter` as an id. The keyboard
handling is the `PersonFilter` hook in `assets/js/person_filter.js`.

### Export the content list as CSV or JSON

Editors and admins can download what the content list (`/editor`) shows, for a
spreadsheet or a script, as CSV or JSON. The download holds the rows the list
would show for the same filters, so there is nothing new to learn about which
rows are in it.

1. Open **Content** (`/editor`) and set the list up as you want it: choose a
   content type, a status, a search, field conditions or a field sort. To
   include custom-field columns, choose one content type and tick them under
   **Columns** first (see "Show custom fields on the content list" above).
2. In the header bar click **Export**. The panel reads *Export 214 matching*
   (the number of rows the download will hold) and *Exports the columns shown
   in the list.*
3. Click **Download CSV** or **Download JSON**. The browser saves
   `content-<type>-<date>.csv` (or `.json`; `content-all-…` for all types).
4. To download only some rows, tick them in the list and click **Export
   selected** in the bar that appears. That file is always CSV.

If the panel reads *More than 10,000 rows — narrow the list first*, add a
filter; the download would be refused.

**What is in the file.**

- Always, in this order: `id`, `type`, `title`, `slug`, `status`, `locale`,
  `updated_at` (ISO 8601).
- Then the custom fields you chose under **Columns** for that content type
  (the first four, as the list shows them), headed by the field's name. A
  field named like one of the seven above is headed `fields.<name>`. With
  "All types" on a site with several types there are no field columns.
- In JSON the file is one array; each record is an object with the seven keys
  and a `fields` object holding the field columns.
- Nothing else is exported: no body, blocks or translations.
- The columns are your saved ones, never taken from the link, so a link
  cannot widen what a download holds.

**Which rows.** The types you can author, the same as the list (a type you can
read but not author is not listed and cannot be exported; asking for it gives
*You cannot export that content type.*). Every read runs as you, so a record
you cannot read is absent. With "All types" the types are exported one after
another, a type at a time, not merged into one order as the list does. The
list's status, search, locale and other filters, its field conditions (`cf`)
and its field sort carry over. A `cf` condition on a private field is accepted
for an editor even when that column is not exported, as in the list.

**Export selected** ignores every filter except the type: a selection made
before you changed a filter is not narrowed by it. It takes at most 100 rows
(the ids travel in the address); above that the button is disabled and says
*Select at most 100 rows to export.* Ids that do not exist, or that you
cannot read, are simply missing from the file.

**Private fields.** Private fields, and every user field (a user field is
always private), are left out unless you tick **Include private fields** in
the Export panel. The box appears only when the type has such a field you
could show as a column. Ticking it changes the download links; it does not
change the list. A private field your role hides from you
([granular-rbac.md](granular-rbac.md#per-custom-field-grants-and-read-restrictions))
is never exported, with or without the box, and `private=1` does not bypass it.

**What a cell holds.** The file is data, not a copy of the screen, so some
values differ from the on-screen text:

| Field | CSV | JSON |
| --- | --- | --- |
| number | the number | a number |
| boolean | `true` / `false` (not Yes / No) | `true` / `false` |
| select | the option's stored value, not its label | the same |
| media | the file name (not the alt text) | the file name |
| reference | the target's title as you can read it | `{"id": "…", "label": "…"}` |
| user | the person's name, never the email | the name |
| a list (#2679) | one cell: each item as above, joined with `; ` (`mint; sage`, `3; -5`) | an array of the items as above (`["mint", "sage"]`, `[3, -5]`) |
| unreadable or deleted target | `Unavailable` | `{"id": null, "label": "Unavailable"}` for a reference; `Unavailable` otherwise |
| empty | an empty cell | `null` |

The title saved inside a reference field is never written, so a download
cannot show a title the list would hide. In a list's CSV cell every text item
gets the formula guard where it sits, not just the cell's first character:
`mint; =cmd()` is written `mint; '=cmd()`. Numbers in a list are not guarded,
but a cell that starts with a negative number is text, so it is guarded as a
whole (`'-5; 3`). Long values are not cut at 80
characters.

**Limits.**

- **10,000 rows.** The rows are counted first; over the limit the answer is
  HTTP 413 with *This export has more than 10,000 rows. Narrow the list with a
  filter and try again.* Nothing is truncated.
- **60 seconds.** A download that runs longer is stopped.
- **10 downloads a minute per account.** The console's other downloads
  (redirects, security log, backups) count toward the same ten. Over it the
  answer is 429 with a `Retry-After` header. A refused request (not an editor, an unknown type, a
  too-large export) spends one of the ten as well. The count is kept per
  server node, so a cluster admits ten a minute on each node. A `HEAD` request
  is answered with headers only and is not counted.

**What can go wrong.**

- *Exporting content needs an editor account.* (403) A viewer, or a request
  without a session. Always JSON.
- *You cannot export that content type.* (403) The type is outside the ones
  you can author.
- *The selection is not a list of content ids.* (400) `ids` was empty or held
  something that is not a UUID.
- *Select at most 100 rows to export.* (400)
- *This export has more than 10,000 rows…* (413)
- A download that is cut off. The count and the stream are not one step, so
  the limits are enforced again while streaming. If rows were added past the
  limit, the 60 seconds ran out, or the database failed part-way, the server
  drops the connection **without finishing the response**: a CSV stops
  mid-file and the browser reports a failed download, and a JSON file never
  gets its closing `]`, so it does not parse. A file that parses completely is
  complete. Narrow the list and download again. The security log records how
  far it got (below).

**For scripts.** The two URLs take the same query parameters as `/editor`
(`type`, `status`, `q`, `cf`, `sort`, …) plus `ids` (comma-separated UUIDs)
and `private=1`, and authenticate with the signed-in browser session; there is
no API-key access. For example, with a session cookie:

```
GET /editor/content/export.csv?type=product&cf=price:gte:10&sort=-field:price
```

```
HTTP/1.1 200 OK
content-type: text/csv; charset=utf-8
content-disposition: attachment; filename="content-product-2026-11-07.csv"
cache-control: no-store

id,type,title,slug,status,locale,updated_at,price
2d1c…,product,Saffron,saffron,published,en,2026-11-05T09:12:44Z,12.5
```

The response is chunked, so there is no `content-length`. CSV starts with a
UTF-8 byte order mark so Excel opens it as UTF-8 (`KilnCMSWeb.CSV.parse/1`
strips it). A text value that starts with `=`, `+`, `-`, `@`, a tab or a
carriage return is prefixed with `'` so a spreadsheet does not run it as a
formula; real numbers are exempt, so `-5` in a number field stays `-5`, while
the text `-5` or `=1+1` in an integer field is still guarded. The filename is
the type name reduced to letters, digits, `-` and `_`.

**Configuration.** Both limits can be changed; the defaults are the ones above.

```elixir
config :kiln_cms, :content_export,
  max_rows: 10_000,
  time_limit_ms: 60_000
```

**The audit record.** Every download that starts streaming leaves one
**Content exported** entry in the site's
[security log](security-events.md#find-who-exported-private-fields) (#2377),
written when the download ends, whether it finished, the browser went away, or
a limit or an error stopped it. It names the person, the IP address and the
browser, and stores as metadata the type scope (`type`, `all` for all types),
`format`, the `rows` actually sent, the field `columns` (names, cut between
names at 200 characters) and `column_count`, `include_private` (a private field was among the columns
written), how it ended
(`outcome`: `complete`, `disconnected`, `time_limit`, `row_limit` or
`failed`) and, for **Export selected**, how many ids were `selected`. Never a
cell value, the filter or search text, or the ids themselves. Only admins can
read it, and it is kept and pruned with the rest of the log (365 days unless
the site sets otherwise). A refusal (403, 400, 413, 429) and a `HEAD` request
are not recorded, since no content left; nor is a download whose connection
process is killed mid-stream (for example by a node stopping during a
deploy), because the entry is written as the stream ends. The write is best
effort: if it fails, the download is unaffected, and the failure is logged and
counted as `[:kiln_cms, :security, :event_failed]`.

To answer "who exported the private fields?": as an admin open **Security
log**, choose **Content exported** under **Event**, select **Apply**, and read
the line under each entry, for example `CSV · product · 214 rows · private
fields included · columns: price,cost`.

**Observing it.** Each download that ends, finished or not, also writes one
Logger line, `content export`, and one telemetry event with measurement
`%{rows: n}` and metadata `user_id`, `org_id`, `type` (`all` when no type was
chosen), `format`, `rows`, `columns` (a list of names), `include_private` (here: whether `private=1` was
asked for, as before) and `outcome` (an atom); the `:exception` event also
carries `kind`, `reason` and `stacktrace`, as a `:telemetry` span's would:

- `[:kiln_cms, :content_export, :stop]` for `:complete` and `:disconnected`
  (the download ended, finished or abandoned by the browser);
- `[:kiln_cms, :content_export, :exception]` for `:time_limit`, `:row_limit`
  and `:failed` (the stream aborted; the error is re-raised after the event).

Before #2377 an aborted download emitted nothing and `:stop` had no
`outcome`. `:stop` still fires for the same downloads as before; a handler
that wants aborts attaches to `:exception`, and one that must tell a finished
download from an abandoned one reads `outcome`.
Neither event carries a cell value, the filter text or the ids.

**For code.** `KilnCMSWeb.EditorLive.ListScope` holds the list's scope, shared
by the screen and the download: `types/2`, `filter_ctx/4`, `column_type/2`,
`export_count/6` and `export_path/3`. `KilnCMSWeb.ContentExport` reads the pages
(keyset, 100 rows each, an explicit `select`, references looked up once per
page) and `KilnCMSWeb.EditorLive.FieldCells.value/3` resolves a cell once for
the screen, the CSV (`csv_value/1`) and the JSON (`json_value/2`), so they
cannot disagree about who may see a reference's target. The route handler is
`KilnCMSWeb.ContentExportController`.

### Constrain the values of a field

A field can refuse values that are out of range, too long, in the wrong shape
or already taken. The rules live in the field's `validation` map, are checked
on **every** write (the editor, JSON:API, GraphQL, MCP, importers), and an
editor sees the failure as an error under the field, naming it.

| Constraint | Applies to | Meaning |
|---|---|---|
| `min`, `max` | `:integer` (whole numbers), `:float` | Inclusive bounds |
| `min_length`, `max_length` | `:string`, `:url`, plain `:text` (`format: :plain`) | Length in characters (graphemes) |
| `pattern` | the same text types | A regular expression the **whole** value must match |
| `pattern_message` | with `pattern` | The sentence an editor reads when it does not match |
| `unique` | `:string`, `:url`, `:integer`, `:float`, `:date`, `:datetime`, `:slug` | No other document may hold the same value |
| `palette` | `:color` | The hex colors the field may hold: 1 to 64 entries, `#rgb` or `#rrggbb` |
| `json_schema` | `:json` | A JSON Schema (draft 2020-12) the value must satisfy |

A plain `:text` field takes the text rules but not `unique`. A rich `:text`
field takes no constraints (its value is HTML, so its length means nothing),
nor do the other types. Constraints a type does not take are
refused when the definition is saved, as are unknown keys, `min` above `max`,
a default value that breaks the field's own rules, and a pattern that is not a
valid regular expression.

**Set them** in `/editor/fields` (admin only): open or create a field, and the
form shows a **Validation (optional)** group with only the controls its type
takes (*Minimum value*, *Maximum value*, *Minimum length*, *Maximum length*,
*Pattern*, *Message when it doesn't match*, *Palette*, *JSON Schema*, *Unique*).
A **Slug** field shows *Unique* too (before 1.13.0 the console left it out).
Saving the form keeps any stored constraint the type takes that the form did
not post, so editing a field's label never drops a rule set through the API or
field sync. Clearing an input that is shown still clears its rule, and changing
the field's type drops the rules the new type does not take. Or send
`validation` on
the field definition (it is a public attribute, so it appears in the JSON:API
field-definition payload and the OpenAPI document):

```json
{"field_type": "string", "name": "sku", "label": "SKU",
 "validation": {"pattern": "[A-Z]{3}-[0-9]{4}", "pattern_message": "Use three capitals, a dash and four digits.", "unique": true}}
```

Saving `{"sku": "abc"}` on a record of that type then fails with
`SKU (sku): Use three capitals, a dash and four digits.`. Without a
`pattern_message` it reads `SKU (sku) doesn't match the required format`.
The other messages are `… must be at least 3`, `… must be at most 10`,
`… must be at least 2 characters long`, `… must be at most 5 characters long`.

How the rules behave:

- **Blank values are not checked.** A blank optional field is simply empty;
  `required` is what makes it mandatory.
- **A list is checked per item**, and the message names the item by its
  position as the list is stored, counting from 1 (one item per line, blanks
  and dropped repeats left out): `Tags (tags) item 2 must be at most 20
  characters long` (a list of strings, numbers, dates, links, …; see
  [Make a field hold a list of values](#make-a-field-hold-a-list-of-values)). A
  `:group` field checks each row's sub-fields against their own `validation`;
  a row is still named by its index from 0, `dosages[2].unit` for the third
  row's unit, as is a flexible field's block (`sections[2]._type`).
- **A pattern must match the whole value.** `[0-9]+` accepts `123`, not
  `a123`; you do not write `^…$`. A pattern is at most 200 characters (so is
  its message), is unicode-aware, and runs with match limits: a value over
  2,000 characters, or a pattern that backtracks without end, counts as *not
  matching* instead of hanging the save.
- **Stored values are grandfathered.** A value equal to what the record
  already holds is not re-checked, so tightening a rule never blocks an edit
  to some other field; it applies once that field's value changes. Adding a
  tag to a list that holds one now-too-long tag still saves: on a list only
  the items it did not already hold are checked. Existing data is
  not rewritten or reported.
- **Restore, promote and copy skip the value rules.** A version restore, a
  dynamic type's promotion and a content copy carry values that were valid
  when written, so a rule tightened since does not fail them; it applies on
  the next edit. `unique` is the exception: it is still enforced for a
  restore (from versions or from the trash). A duplicated document starts with
  its unique fields **blank**, so the copy does not claim the original's value.

#### Unique values

A custom field has no column of its own, so there is no database index behind
`unique`. The write path enforces it instead (`KilnCMS.CMS.UniqueValues`): a
lookup while the editor validates, then a transaction-scoped advisory lock on
the value and a second lookup in the transaction, so two saves racing for the
same value cannot both win. The loser gets `SKU (sku) is already in use` (the
message never names the other record, which the writer may not be allowed to
read), or `… is being changed by another save at the same time. Try again`.

- The match is **exact and case-sensitive** on the trimmed value, within the
  same organization, content type and **locale**: translations of one document
  may share a value.
- Trashed records are ignored; drafts and archived records count.
- A working copy only stages a value. The check runs when it reaches the live
  `custom_fields` (publish, or the fold on unpublish); the check while staging
  is advisory.
- `unique` is refused on a `multiple` field, a field inside a group or a
  relationship, a field shared between locales, and a field with a default.
- **Turning `unique` on is refused while the data already repeats**: the save
  fails with `can't require unique values yet: 2 values are shared by several
  records (…). Make them distinct first`. Fix the records, then save again.
- **There is no database backstop.** Raw SQL, `update_all` and a database
  restore bypass the check, and a field made unique while an older node was
  still writing can lag. Audit with the read-only task below.

```bash
mix kiln.fields.duplicates                       # every type of the default org
mix kiln.fields.duplicates --org acme --type herb --samples 20
```

It lists, per content type and field, the repeated values (scoped exactly like
the runtime check), writes nothing, and **exits non-zero** when it finds any,
so it can gate a deploy.

The schema export reports a field's rules as annotations, not as JSON Schema
assertions, because a stored value may predate a rule: `x-kiln-minimum`,
`x-kiln-maximum`, `x-kiln-min-length`, `x-kiln-max-length`, `x-kiln-pattern`
and `x-kiln-unique`, plus `x-kiln-palette` (a color field's normalized hex list) and
`x-kiln-json-schema` (a JSON field's schema, whole). `pattern_message` is not exported. On a `multiple`
string field the text rules apply to each item.

#### Limit a color field to a palette

1. In `/editor/fields` (admin only), open or create a `:color` field.
2. In **Validation (optional)**, fill **Palette** with hex colors separated by
   commas or spaces, for example `#0f172a, #2563eb, #f59e0b`, and save.
3. Open a document of that type. The field now shows one swatch per color
   (and **None** when the field isn't required) instead of a text input.

Through the API the same rule applies: a color outside the palette is refused
with *Accent (accent) must be one of the palette colors*, while `#F80` is accepted when
`#ff8800` is in the palette (values are compared after tidying). A field
default must be in the palette. A color stored before the palette narrowed
stays as the current value until someone changes it. An empty palette, more than
64 entries or an entry that isn't a hex color is refused when the definition
is saved (*expected 1 to 64 hex colors such as #ff8800*).

#### Check a JSON field against a JSON Schema

1. In `/editor/fields`, open or create a `:json` field.
2. Paste a schema into **JSON Schema** and save:

   ```json
   {
     "type": "object",
     "required": ["dosage"],
     "properties": {"dosage": {"type": "integer", "minimum": 3}}
   }
   ```

3. Saving `{"dosage": 1}` to the field, in the editor or the API, now fails with
   *Spec (spec) doesn't match its JSON Schema: /dosage: value 1 is lower than minimum 3*
   (`/dosage` is the JSON Pointer of the offending value; at most five
   problems are listed, separated by `;`).

The schema is admin input that runs on every write, so it is bounded and
cannot reach out:

- Draft 2020-12 only; `$schema`, if present, must be
  `https://json-schema.org/draft/2020-12/schema`. `format` is an annotation,
  not asserted.
- At most 16 KB encoded, 16 levels deep and 1,000 values.
- `$ref` must point inside the schema (`"$ref": "#/$defs/dose"`). A `$ref` not
  starting with `#`, and `$id`, `$dynamicRef`, `$recursiveRef` and
  `$dynamicAnchor`, are refused when the definition is saved. Nothing is ever
  fetched.
- A check has a 1-second deadline; a schema too expensive to evaluate (a
  pathological `pattern`) fails the write with *took too long to check
  against the schema*. The deadline covers only the check of the value: the
  schema is built first, outside it, so a slow first build on a cold or busy
  node does not refuse a valid value (#3063).
- The value must first pass the JSON field's own limits (64 KB, 32 levels,
  5,000 values). Values stored before the schema was set aren't rechecked until
  they are next written.

A definition that breaks these is refused on save with *json_schema is not
valid: …* (for example *may only reference itself (a "$ref" starting with
"#")*, or *expected a JSON Schema object*).

### Geolocation fields

A `:geolocation` field stores a structured coordinate — `lat` and `lng`, plus
an optional map `zoom` and a place `label`:

```elixir
CMS.create_field_definition!(%{
  content_type: :page, name: "venue", label: "Venue location",
  field_type: :geolocation
}, actor: admin)

CMS.create_page!(%{title: "Venue", slug: "venue",
  custom_fields: %{"venue" => %{"lat" => "51.5074", "lng" => "-0.1278"}}},
  actor: editor)
#=> %{"venue" => %{"lat" => 51.5074, "lng" => -0.1278}}
```

The editor renders one labelled input per part. Writers may also post a
`"51.5074, -0.1278"` string, which is what a `default` must be (that column is
a plain string). Latitude is bounded to ±90 and longitude to ±180, so a
transposed pair is usually caught rather than silently relocated.

On the fired `:json_ld` surface each populated geolocation field becomes the
document's `contentLocation` — a schema.org `Place` carrying `GeoCoordinates`
— so structured data falls out of the type with no per-type wiring.

### Date-range and recurrence fields

A `:datetime_range` field is what makes a content type an **event**: when
something starts and ends, in a named timezone, optionally all-day. A
`:recurrence` field alongside it makes that event repeat.

```elixir
CMS.create_field_definition!(%{
  type_definition_id: td.id, name: "when", label: "When",
  field_type: :datetime_range
}, actor: admin)
```

Values are stored as **local wall time plus an IANA zone**, not as a UTC
instant, and expansion is wall-clock so a weekly event holds its local time
across a DST change. A type carrying one gets `.ics` calendar routes
automatically; set the type's `schema_org_type` to `Event` (or a subtype) to
also fire a `schema.org/Event` node. See [events.md](events.md).

### Computed fields

A `:computed` field derives its value from the rest of the document instead of
being typed by an editor. The definition carries a `compute` formula
(`KilnCMS.CMS.Computed`):

```elixir
CMS.create_field_definition!(%{
  content_type: :post, name: "reading_time", label: "Reading time",
  field_type: :computed, compute: "{{ reading_time(body) }} min read"
}, actor: admin)
```

- **Syntax**: literal text plus `{{ … }}` expressions. A template that is
  *only* an expression keeps the native type (`{{ word_count(body) }}` → an
  integer); anything else is string interpolation. When every expression in
  an interpolated template is blank, the value is blank: `{{ size }} EU` on a
  record without a size has no value, not the value "EU".
- **References**: `title`, `slug`, `locale`, `excerpt`, `body` (the block
  tree's plain text), `seo_title`, `seo_description`, `seo_keywords` — then the
  record's other custom fields by name. `field.<name>` always means the custom
  field, for names that collide with a document scalar.
- **Functions**: text (`word_count`, `reading_time`, `char_count`,
  `slugify`, `upcase`, `downcase`, `capitalize`, `trim`, `truncate`,
  `replace`, `concat`, `join`), numbers (`sum`, `avg`, `count`, `subtract`,
  `product`, `divide`, `round`, `min`, `max`), conditions (`if`, `equals`,
  `greater_than`, `less_than`, `contains`, `is_empty`, `and`, `or`, `not`,
  `default`) and dates (`days_between`, `years_between`, `today`, `year`,
  `format_date`). A condition
  holds unless it is blank, `false`, `0`, the text `"false"`, or an empty list
  or map; a list or map value (a gallery, a reference) is empty only when it
  holds nothing. `sum`, `avg`, `min` and `max` skip non-numbers and read a
  list's items one by one ([Read a list in a formula](#read-a-list-in-a-formula));
  with no number, `min` and `max` compare dates instead. `product` is
  blank unless every factor is a number, and a blank is neither more nor less
  than anything. There is no `eval`: the allowlist *is* the sandbox, and an
  unknown function or wrong arity fails when the **field is defined**, not
  silently per record.
- **Read-only**: the write pass never consults the submitted payload, so a
  computed field cannot be set through the editor, JSON:API, GraphQL or MCP.
- **Evaluated twice**: on write (so the value is stored and participates in
  search, embeddings and `custom_filter`/`custom_sort`) and again on fire (so
  **editing a formula reaches published content on the next fire**, with no
  re-save sweep). A stale stored value therefore never reaches an artifact.
- **Chaining**: a formula may reference another computed field of the type
  (`{{ sum(subtotal, shipping) }}` over a computed `subtotal`). The computed
  fields are evaluated in dependency order, so each sees the values of the
  ones it reads — on write, on the computed-only refresh after a document
  edit, on fire and in a slug or alias pattern's `[field:…]` token alike
  (`KilnCMS.CMS.Computed.derive/3`). A **loop** — a field reading itself,
  directly or through others — has no value, so it is refused when the field
  is defined or edited, naming the loop (`the formula makes a loop: total →
  subtotal → total`). That includes defining the field that would close a
  loop with existing ones.

### Read a list in a formula

A list field (a list of numbers, dates, phrases or terms; see
[Make a field hold a list of values](#make-a-field-hold-a-list-of-values))
is read item by item. A list of people is the exception: a person field is
always private, so a formula reads it as empty, as it does any private field,
and a title template that names it is refused.

| Formula | Over `scores = [3, 4, 3]`, `tags = ["mint", "sage"]`, `harvests = ["2026-05-01", "2026-09-14"]` |
| --- | --- |
| `{{ sum(scores) }}` | `10` |
| `{{ avg(scores) }}` | `3.3333333333333335` (a float; wrap it in `round(…, 1)` for `3.3`) |
| `{{ count(scores) }}` | `3`: the non-blank items (`count(a, b)` counts the values that are set) |
| `{{ max(harvests) }}` | `2026-09-14`: with no number among the items, `min` and `max` compare dates and date-times and answer the item as stored |
| `{{ tags }} tea` | `mint, sage tea`: interpolation joins the items with `, ` |
| `{{ upcase(tags) }}`, `{{ contains(tags, "sage") }}` | `MINT, SAGE`, `true`: every text function reads the joined text |
| `{{ join(" / ", tags) }}` | `mint / sage`: `join` puts its separator between the items |

- `sum`, `avg`, `min` and `max` mix lists and single values:
  `{{ sum(scores, bonus) }}` adds a single `bonus` to the list's total.
  Numbers win over dates: `min` and `max` look at dates only when no
  argument holds a number.
- A date counts as the start of its day, so it comes before a date-time on
  the same day.
- Only plain items count. An object inside a list (an image of a gallery, a
  value left by an old shape) is no number, no date and no text, though
  `count` still counts it. A value stored before the field became a list
  reads as a one-item list.
- A template that is only `{{ tags }}` still yields the list itself, as any
  single expression keeps its native value. A title template renders it as
  its items joined (`{{ field.herbs }}` → `Mint, Sage`), and a slug or alias
  pattern's `[field:herbs]` as their slug (`mint-sage`). An
  [SEO pattern](seo.md#per-type-default-patterns) is the
  exception: there `[field:herbs]` on a list is empty.
- **Stored values are recomputed on the next save.** A computed value
  stored before formulas read lists keeps its old answer until that record
  is saved again (or re-fired: the fired artifact always derives afresh).
  Nothing is backfilled.

**Date-relative values: `today()` and the daily refresh.** Ages, countdowns
and "expired?" flags need the current date:

```text
{{ days_between(today(), event_on) }} days     → 3 days (negative once past)
{{ years_between(born, today()) }}             → 36
{{ if(less_than(expires_on, today()), "Expired", "Current") }}
```

A formula runs on write *and* again on fire, so a clock read inside the
engine would let a record's stored value and its artifact disagree. Instead
`today()` answers a date **pinned once per evaluation pass** and handed to
the engine in its context (`KilnCMS.CMS.Computed.Context`):

- "Today" is the **site's** date — the day in the deployment's timezone,
  `config :kiln_cms, KilnCMS.Events, time_zone:` (UTC unless set), the zone
  the events index already counts days in.
- A write pins it on the changeset; the slug, the alias and every computed
  field in that write read the same date, and the fire it enqueues carries it,
  so the artifact matches what was stored even if the fire runs after
  midnight. Publishing re-derives computed fields on the publish day.
- A formula that calls `today()` anywhere is **time-dependent**
  (`Computed.time_dependent?/1`). Once per site day — the first hourly tick
  after the site's midnight — the `:refresh_time_dependent` scheduled action
  on `FieldDefinition` (`KilnCMS.CMS.Computed.DailyRefresh`) re-derives the
  **published** records of every type with such a field, as the
  `:computed_fields` system actor, and re-fires the ones whose value moved.
  The write is versioned (the sync API reports it) but sends no webhook,
  keeps `updated_at`, and never bumps the lock an open editor holds; an
  editor who saved meanwhile wins. Drafts move on their next save or publish.

So a value is right **for the whole day**, not to the second, and moves
overnight. To refresh by hand (after changing the timezone, say):
`CMS.refresh_time_dependent_fields(Date.utc_today(), actor:
KilnCMS.SystemActor.new(:computed_fields))`.

**Building a formula without writing one.** Custom fields → Add a field →
*Computed* opens the formula builder, in two views over the same `compute`
formula:

- **Recipe** — pick a common computation (reading time, word count, a value
  with a label, combine values, URL slug, shortened text, first non-empty
  value, total, multiply, percentage, *if … then …*, days between dates, days
  until a date, age in years) and
  fill its blanks from dropdowns of the document's values and the type's other
  fields, computed ones included (less any that already read this one). The page shows the formula the recipe writes
  (`KilnCMS.CMS.Computed.Recipes`).
- **Formula** — write the template by hand, with buttons that insert a value
  or a function at the caret, and every function listed with its signature and
  what it does. `today()` sits under *Dates*, marked as refreshed daily.

Both preview the result live against the type's most recently edited
documents (or sample text when there are none), through the same evaluator
the save and publish paths use — on today's site date, with a note under the
result when the formula is time-dependent. Nothing extra is stored: editing a field
re-reads its formula, and opens it in the recipe view when it is exactly a
recipe's output, in the formula view otherwise — so a formula changed by hand
is never rewritten by a recipe.

**When to use a real attribute instead.** Custom fields cover the long tail of
editor-owned fields. A field that is core, needs a DB constraint/index, or is
filtered/sorted on every request still belongs as a hand-declared Ash attribute
on the resource (with a `mix ash.codegen` migration). Custom fields are jsonb,
queryable via `custom_filter`/`custom_sort`. Equality, `in` and list
membership use one GIN index over the whole `custom_fields` column; range
filters and sorting read an index only for a field named in
`config :kiln_cms, :indexed_custom_fields`, and scan the type's rows
otherwise. See
[Which custom filters use an index](json-api.md#which-custom-filters-use-an-index).

### Build record titles from fields

Some types have no natural title to type: a person is "Smith, Jane", an event
is its venue and date. A type can carry a **title template** that builds each
record's `title` from its other fields every time it is saved. It is the
computed-field language above (`KilnCMS.CMS.Titles` for the rules), so the
syntax and functions are the ones you already know:

```text
{{ field.last_name }}, {{ field.first_name }}
{{ field.last_name }}, {{ field.first_name }} ({{ field.city }})
```

**Set it on a dynamic type** (admin):

1. Open **Content types** (`/editor/types`). Create the type if it is new,
   then define the fields the template will read in **Fields**
   (`/editor/fields`).
2. Back in **Content types**, edit the type and fill in **Title template
   (optional)** with `{{ field.last_name }}, {{ field.first_name }}`.
3. Save. A syntax error, a reference to `title` or `slug`, a private field or
   a field the type does not define is refused with a message under the box.
   The field names are checked only when you edit an existing type: a
   template typed into the create form is checked for syntax and `title` /
   `slug` alone, and a name the type never defines reads as empty.
4. Open or create a record of the type. **Title** is read-only, with
   "Generated from the template on save". Fill in the last and first name,
   save, and the title reads "Smith, Jane".

**Set it on a compiled type** in the `use` line (a bad template fails the
build):

```elixir
use KilnCMS.CMS.Content,
  type: :person,
  title_template: "{{ field.last_name }}, {{ field.first_name }}"
```

How it behaves:

- **The template always wins.** The title is overwritten on create, update and
  autosave. A `title` sent over the JSON:API, GraphQL or MCP is accepted and
  ignored, not refused, so an older client keeps working.
- **A blank result keeps the title.** When every field the template reads is
  empty, nothing is derived: a record keeps its title, and a new one keeps
  the title it was given (the editor's "Untitled").
- **Not readable:** `title` and `slug` (the title is the output, the slug
  comes from it), directly or through a computed field that reads them, and
  private fields, because a title is public.
- **The slug follows the title.** The scaffold `untitled-…` slug of a new
  draft is replaced by one derived from the generated title. A slug that is
  already real, a published page's included, never changes when a source field
  does.
- **Working copies.** On a live document the held title is derived when the
  draft is saved and goes live with *Publish changes*, which derives it once
  more from the fields that go live.
- **Existing records.** Saving a changed template on a dynamic type queues a
  background re-derive of that type's records (published ones are retitled
  live; ones with a pending working copy are skipped until published).
  Clearing a template changes no titles. For a compiled type, run this after
  the deploy that changed the template:

  ```bash
  mix kiln.titles.regenerate --type person            # --org <uuid> for a specific site
  #=> Done: 12 retitled, 1 skipped (working copy), 0 failed, 340 scanned.
  ```

  It is safe to re-run: a record already at its derived title is not written.
- **Limits.** Renaming a field rewrites a dynamic type's template with it
  ([Patterns follow a rename](#patterns-follow-a-rename)). Field names are
  checked when the template changes, not when a field is later deleted (a
  dangling reference reads as empty); and
  not when a type is created, nor for a compiled type's fields. A computed
  field that reads `title` is not re-run when a working copy is promoted.
- **Unrelated:** `names_record` fields only add words to search; they never
  touch the title.

The template travels with the type in
[field sync](field-sync.md#the-file) (`definition.title_template`).

What can go wrong: *"can't read title, slug: the title is built from this
template and the slug from the title"* (remove the reference);
*"can't read the private field …: a title is public"*;
*"reads …, which this type has no field for"* (define the field first, or fix
the name); *"isn't a valid template: …"* (syntax); *"is too long (at most 500
characters)"*. A title that stays unchanged after a save usually means every
field the template reads was empty.

### Make a field conditional

A field can appear only when another field has a certain value, and be
required only then: a "Reason" that shows up when "Kind" is "Other", a "Venue"
that is required for events. You need the admin role. Rules are per field and
read the fields beside it (the same content type or dynamic type, or, for a
group's sub-field, the same row).

1. Open `/editor/fields`, find the field and choose **Edit** (or fill in the
   **Add a field** form for a new one).
2. Expand **Conditions**. It lists **Show when** and **Required when**. If it
   says there are no other fields to test yet, the type has no text, number,
   date, yes/no or choice field to read.
3. Under **Show when**, choose **Add a condition**. Pick the field, the test
   (**is**, **is not**, **is one of**, **is empty**, **is not empty**, and
   **is greater than** / **is less than** for number and date fields, and
   **contains**, **does not contain**, **starts with** / **ends with** for
   text, URL and choice fields) and the value. For **is one of**, type the
   values separated by commas.
4. Add more tests if you need them. With two or more, a selector appears:
   **All of these are true** or **Any of these is true**.
5. Do the same under **Required when** if the field should be mandatory only
   in some cases.
6. Save (**Add field** or **Save**). The Conditions heading now shows how many
   conditions the field has.
7. Open a document of that type. Change the field the rule reads: the
   conditional field appears or disappears at once, and saving is blocked
   with "is required" while a **Required when** rule holds and the field is
   empty.

The same rule, as a code interface call:

```elixir
CMS.create_field_definition!(%{
  content_type: :post, name: "reason", label: "Reason",
  field_type: :string,
  visible_when: %{"field" => "kind", "op" => "eq", "value" => "other"},
  required_when: %{"all" => [
    %{"field" => "kind", "op" => "eq", "value" => "other"},
    %{"field" => "reviewed", "op" => "eq", "value" => true}
  ]}
}, actor: admin)
```

A rule is a leaf (`field`, `op`, `value`; `empty` and `not_empty` take no
`value`, `in` takes a list of 1 to 50, and `contains`, `not_contains`,
`starts_with` and `ends_with` take a non-blank string) or an `all` / `any` list of rules,
nested at most 3 levels with at most 10 tests. The same attributes read back as
`visible_when` / `required_when` on a field definition in
`?include=field_definitions` ([json-api.md](json-api.md)) and in the OpenAPI
document; JSON:API and GraphQL do not create or edit definitions.

What to know before relying on it:

- **Hidden is not private.** A hidden field keeps its stored value, and the
  JSON:API, GraphQL, search and computed fields still see it. Mark the field
  **Private** to keep a value out of public reads.
- **The server enforces it on a normal write.** A hidden field is never
  required. A value sent for a hidden field is still checked and stored. A
  restore and a copy that drops custom fields skip **Required when**, and a
  record saved before the rule existed is not rechecked by an unrelated
  write.
- **No cascade.** A rule reads the stored or submitted value of the field it
  names even if that field is itself hidden.
- **Dates and times.** `is greater than` / `is less than` compare numbers and
  ISO dates or datetimes with seconds, and are false when a value can't be read
  as one. The browser's `datetime-local` input sends no seconds, so on a
  datetime field these two tests never hold; use a date field, or `is empty`
  / `is not empty`.
- **Text tests ignore case.** `contains`, `starts_with` and `ends_with`
  trim and lowercase both sides, so `starts_with "http://"` also matches
  `HTTP://…`. On a multiple field a test holds when any item matches, so
  `not_contains` holds only when no item contains the text. They match only
  text: a number field can't use them.
- **Renaming and removing.** Renaming a field rewrites the rules that read it.

If saving a definition fails, the message appears under **Conditions**:

| Message | Meaning |
|---|---|
| `is not a valid condition: it …` | The rule has a bad shape, an unknown operator, a missing value, or exceeds the depth or size limit. |
| `names X, which is not a field beside this one` | The field was removed or sits in another type or group. |
| `can't depend on the field itself` / `would depend on itself through other conditions` | A self reference or a cycle. |
| `can't depend on X, a private field` | A private value may not steer what a viewer sees. |
| `can't depend on X: a … field has no simple value to test` | Only text, number, date, yes/no and choice fields can be read. |
| `can't compare X with greater/less than: it is not a number or a date` | `gt` / `lt` on another type. |
| `can't compare X with greater/less than: it holds a list` | `gt` / `lt` on a list field (`multiple`). |
| `can't match text in X: it is not a text, URL or choice field` | `contains`, `not_contains`, `starts_with` or `ends_with` on a number, date or yes/no field. |
| `is not available for a link field` / `… for a computed field` / `… for a group field` | These carry no conditions. |
| `is used in the conditions of …; remove those conditions first` | Deleting a field other rules read. |
| `… reads this field in its condition: …` | Changing the type of, making private, or making a list of a field another rule reads in a way the change would break. |

A rule nested beyond one level (set through the code interface) is shown in
the admin UI with a note and a **Remove condition** button; it is left as it is
until removed.

### Give a field a dynamic default

A field's **Default value** is fixed text. For dates, owners and locales the
useful default is computed when the record is created. In `/editor/fields`
(admins), the **Default comes from** select on a new or existing field offers,
for the field's type:

| Source | Value | Field types |
|---|---|---|
| **Today's date** (`today`) | the site's current day, the same one `today()` answers in a computed formula | date |
| **The current date and time** (`now`) | the moment of creation, UTC, to the second | date and time |
| **The user creating the record** (`current_user`) | the writing person, when they are on the site | person |
| **The site's default language** (`site_locale`) | `KilnCMS.I18n.default_locale/0` (for a choice field, only when it is one of the options) | text line, choice |
| **A copy of another field** (`copy_of`) | the value the same create supplies for the field named under **Field to copy** | any single-valued text, number, date, yes/no, choice or person field, copying a field of the same type |

1. Open **Fields**, add or edit a field of one of those types.
2. Under **Default comes from**, pick a source. For a copy, pick the **Field to
   copy**. The fixed-value input steps aside: a source replaces the fixed
   default.
3. Save. Create a record of that type (in the editor, **New**): the field is
   already filled in.

As a code interface call:

```elixir
CMS.create_field_definition!(%{
  content_type: :post, name: "opened_on", label: "Opened on",
  field_type: :date, default_source: :today
}, actor: admin)
```

What to know before relying on it:

- **Create only.** A value you type always wins. Clearing the field on a later
  edit leaves it empty (a fixed default would put itself back); a field added
  after a record exists is not back-filled. A copy or a restore of a record
  carries its values and defaults nothing.
- **The editor's New button starts from a title-only draft**, so **copy of**
  has nothing to copy there. It works for creates that carry values (the
  JSON:API, imports, forms).
- **Conditions.** A field hidden by its **Show when** rule on the new record's
  values is not defaulted.
- **Field grants.** The default is the system's value, not the editor's edit:
  an editor whose `field_grants` do not cover the field still gets it on
  create, and the grant check ignores it while the payload left the field
  blank. A value the editor supplies for an uncovered field is refused as
  ever.
- **No fit, no value.** No acting user, a locale that is not one of the
  options, or a blank source leaves the field empty; **Required** then reports
  it like any empty field.
- **Rules.** A source the type cannot take is dropped on save, and a source
  clears the fixed default. A copy must name another top-level, single-valued
  field of the same type that does not itself copy, and a private field can
  only be copied into another private one. So you can't make a field private
  while a public field copies it: change that field's default first. A field
  import may change both at once. If a copy
  like that was saved before Kiln refused it, it copies nothing.

### Lay out custom fields as tabs, fieldsets or columns

A type with thirty fields is easier to fill when its Custom fields panel is
split into a few tabs, with short inputs side by side. You need the admin
role. You start from a content type (compiled or dynamic) that already has
some custom fields; nothing about the stored values changes.

1. Open **Fields** (`/editor/fields`) and choose **Edit** on a field of the
   type. In **Section**, type the heading it belongs under, for example
   `Clinical`, then **Save**. Do the same for every field of that section,
   and for the type's other sections. Fields with the same section name are
   one section; the sections appear in the order of their first field, so
   drag a field (or use its arrow buttons) to move a whole section.
2. Below the type's list of fields, a panel headed **Sections of** *type*
   now lists each section in use, in the order the editor shows them. It
   appears once at least one field of the type has a section.
3. For each section, pick **Shown as**:
   - **Accordion: a heading that opens and closes** — the default, and what
     every section was before.
   - **Fieldset: always open, under its heading** — a bordered group with no
     toggle.
   - **Tab: one tab of the type's tab set** — every tab section of the type
     joins **one** tab set, placed where the first of them would be, with
     the tabs in section order. Fields with no section, and accordion or
     fieldset sections, stay outside the tab set, where they fall.

   The choice is saved as soon as you change the select; there is no Save
   button.
4. For an accordion, pick when it **Starts**: **Automatically (open when it
   holds a value)**, **Open (expanded)** or **Closed (collapsed)**. The select
   is disabled for a fieldset or a tab ("Only an accordion opens and
   closes."), and the choice you made is kept for when the section is an
   accordion again.
5. To put short fields side by side, **Edit** a field and set **Width** to
   **Full row** (the default), **Half a row** or **A third of a row**, then
   **Save**. Two half-width fields, or three third-width ones, share a row
   within their section; on a small screen each takes the full row.
6. Open a document of the type in the editor. The **Custom fields** panel
   shows the layout: the tab set with the first tab selected, fieldsets open,
   accordions opening as you set them, narrow fields side by side. Editors see
   the same layout; they cannot change it. After a refused save the tab set
   switches to the first tab holding an error, even if you had picked another
   tab. A tab, accordion heading or fieldset legend holding an error shows a
   red mark; hover it, or listen with a screen reader, for "Has errors".

In the tab set, the keyboard works like any WAI-ARIA tab list: **Tab** moves
onto the selected tab, **Left** and **Right** move to the previous or next
tab and select it (wrapping at the ends), **Home** and **End** go to the first
and last, and **Tab** again moves to the selected tab's panel, then into its
fields.

The same layout as code interface calls (admin actor; for a dynamic type, pass
`type_definition_id:` instead of `content_type:`):

```elixir
CMS.update_field_definition!(dose, %{section: "Clinical", width: :half}, actor: admin)
CMS.update_field_definition!(route, %{section: "Clinical", width: :half}, actor: admin)

CMS.create_field_section!(
  %{content_type: :post, name: "Clinical", display: :tab},
  actor: admin
)
```

`display` is `:accordion` (the default), `:fieldset` or `:tab`; `initially` is
`:auto` (the default), `:expanded` or `:collapsed` and is read only for an
accordion. A section with no `FieldSection` row is an `:auto` accordion, and
the fields admin deletes a row you set back to that default.

File a field under the section before you create its layout:
`create_field_section` refuses a `name` no top-level field of that type is in
(a link field, a group sub-field or a flexible item type's field does not
count), with `{:error, %Ash.Error.Invalid{}}` holding an
`Ash.Error.Changes.InvalidAttribute` on `:name`, *is not a section any
top-level field of this type is in*. A layout with no field would otherwise
be inherited by the next field filed under that name.

`GET /api/schema` (and `mix kiln.export.schema`) reports the layout on each
field, for a client that builds its own form from the schema. Defaults are
left out: `x-kiln-section-display` appears only for a `fieldset` or `tab`
section, and `x-kiln-width` only for a `half` or `third` field. The fields
above export as:

```json
"dose": {
  "type": ["string", "null"],
  "x-kiln-section": "Clinical",
  "x-kiln-section-display": "tab",
  "x-kiln-width": "half"
}
```

A client should gather every field whose section is a `tab` into one tab set,
as the editor does. When an accordion starts open is not exported. Neither
`width` nor the section layouts are part of the JSON:API, GraphQL or MCP
shapes, and they travel between environments with the field definitions
([field-sync.md](field-sync.md)).

What to know before relying on it:

- **Hidden inputs still save.** A field in an unselected tab or a collapsed
  accordion is only hidden: its value submits with the rest of the form.
- **A required field you cannot see is shown on save.** If a required field
  in another tab or a collapsed accordion is empty, saving switches to that
  tab or opens that section so the browser can point at the field.
- **After a refused save the error tab is marked, but may not be selected.**
  Every tab holding an error shows a red exclamation icon, and while you
  have not picked a tab yourself the panel selects the first of them. Once
  you have clicked or arrowed to a tab, a save the server refuses keeps your
  tab selected; look for the icon.
- **Renaming a section.** Rename it on each of its fields. When you rename
  the last field still carrying the old name, the layout moves to the new
  name, unless the new name has a layout of its own already, which is kept;
  either way the old name's layout is gone. The move is decided when you
  click **Save**, from the type's fields as they are then, not as the page
  showed them. From code, `update_field_definition` moves the layout only
  when you pass `carry_section_layout?: true`, as the fields admin does;
  without it the old layout is deleted and the new name starts as a default
  accordion. A write whose layouts can't be kept fails with
  `KilnCMS.CMS.Errors.SectionLayoutNotKept` and writes nothing.
- **A section without fields loses its layout.** Deleting a section's last
  field, clearing its **Section**, or moving it to another section deletes
  the section's layout in the same save, by any route: this page, a field
  sync import, or code. If a field is later filed under that name, the
  section starts as a default accordion. Layouts left behind by 1.9.x and
  1.10.x are deleted by a job about ten minutes after the server starts;
  see [Remove section layouts older releases left behind](#remove-section-layouts-older-releases-left-behind).
- **Width is per section.** A narrow field shares a row only with the
  fields of its own section, and with neighbours in `position` order. A
  conditional field that is hidden leaves no gap.
- **Promoting a dynamic type keeps its layout.** `mix kiln.promote_data`
  moves the type's fields (with their `section` and `width`) and its section
  layouts to the compiled type together.
- **Two admins at once.** The **Sections of** panel saves the row you
  change, then deletes layouts no field names any more, reading both fresh,
  so a section another admin has just added keeps its layout. A field
  **Save** or **Delete** reads the field's current section the same way, so
  a page loaded before another admin moved fields still keeps the right
  layouts. The boot job that removes old layouts checks each one again just
  before deleting it, so a field you file under such a section while it runs
  keeps the layout.

Why a layout is its own row, keyed by the section name: [ADR 0046](decisions/0046-a-sections-layout-is-its-own-row-keyed-by-the-section-name-not-a-setting-on-each-field.md).

### If a section layout does not save

If something does not save, the page shows one of these. The **?** beside
each **Sections of** panel links here.

| Message | Meaning |
|---|---|
| `You can't change custom fields.` | You are no longer an admin of this site (the role was changed after the page loaded). Nothing was written. |
| `Couldn't save the section layout.` | In the **Sections of** panel: the layout write failed, typically because another admin saved the same section's layout at the same moment. Reload the page and set it again. After a field **Save**: the section's layout could not be moved or deleted with the field's new section, so the field was **not** saved either and the form stays open. Reload the page and try again. |
| `Couldn't delete that field: its section's layout could not be removed with it.` | The field was the last of its section, and that section's layout could not be deleted with it, so the field was **not** deleted either. The delete of the layout was refused or failed (a database error); the log has the cause. Reload the page and try again. A layout a newer release wrote no longer causes this: see [Layouts a newer release wrote](#layouts-a-newer-release-wrote). |
| `Couldn't delete that field.` | The field was not deleted: the delete was refused, or another admin deleted the field since the page loaded. Reload the page and try again. |

The page lists the sections as they were when it loaded. A layout you set for
a section another admin has since emptied (by renaming or deleting its last
field) is not kept; reload to see the current list.

### Field settings a newer release wrote

After a rollback, a field can hold a setting that only the newer release knows.
Its row under **Fields** then carries the badge *newer setting*, and the field
goes on working with a fallback:

| Setting | Until you choose another value |
|---|---|
| **Editing** | Text is cleaned when it is saved, and editors see it with its tags |
| **Width** | The field takes the full row |
| **Across locales** | Each translation keeps its own value |
| **Default comes from** | Nothing is filled in |
| What happens when a linked record is deleted for good | It can't be deleted for good |
| **For search engines, the linked records are** | Nothing in particular |

Edit the field to see the stored value. Saving another setting keeps it, so it
works again once you upgrade. Choosing one of the listed values replaces it.
The details for developers are in
[New values in an atom column](releasing.md#new-values-in-an-atom-column).

### Layouts a newer release wrote

After a rollback, a section's layout may hold a `display` or `initially`
that only the newer release knows. This release shows that section as an
accordion that opens by itself, and the **Sections of** panel shows
**From a newer release** in its **Shown as** list. What happens to the
stored layout:

- **Choose a layout in the panel** — your choice replaces it. Choose
  **Accordion** to go back to the default, which stores no layout.
- **Rename the section's last field, or move it to another section** — the
  layout moves as what this release shows: the default, so nothing moves,
  and the newer release's layout is deleted with the old section name.
- **Delete the section's last field, or clear its section** — the layout is
  deleted with it.
- **Save the layout of another section, or let the boot sweep run** — the
  layout is kept, even when no field is in its section any more. The sweep
  counts and logs it (see below).

To delete the layouts that no field is in, see step 4 of
[Remove section layouts older releases left behind](#remove-section-layouts-older-releases-left-behind).

### Remove section layouts older releases left behind

Releases 1.9.x and 1.10.x could leave a section's layout behind after its
last field had gone, and a field filed under that name later took the old
tab or fieldset on. You don't need to do anything: about ten minutes after
each start, a job (`KilnCMS.CMS.SectionLayoutSweep`) deletes every layout no
top-level field of its type is in, on every site, and logs each one at info
with its site, type, name, `display` and `initially`. To run it now, for
example after restoring an older backup, you need shell access to the
running release:

1. List what it would delete:

   ```bash
   bin/kiln_cms rpc 'KilnCMS.Release.prune_section_layouts(dry_run: true)'
   ```

   You see one line per layout, then a summary:

   ```text
   Would delete "Clinical" of {:compiled, :post} in org 0c5f2a3e-7d1b-4c9e-9a6f-2b8d4e1f7a90 (display: tab, initially: auto)
   Section layouts: 1 pruned, 0 skipped (unknown type), 0 kept (unknown layout), 0 failed
   ```

   Add `org_id: "<uuid>"` to look at one site only.
2. Delete them:

   ```bash
   bin/kiln_cms rpc 'KilnCMS.Release.prune_section_layouts()'
   ```

   The lines now read `Deleted …`. Running it again finds nothing more to
   delete (`0 pruned`).
3. To keep a layout it deleted, file a field under that section again and
   set the layout in the **Sections of** panel, using the `display` and
   `initially` from the line.
4. Lines that read `Kept … this release does not know that layout` are
   layouts a newer release wrote, in sections no field is in any more. They
   are kept by default, since rolling forward again would use them. To
   delete them as well, run it with `delete_unloadable: true`, first as a
   dry run:

   ```bash
   bin/kiln_cms rpc 'KilnCMS.Release.prune_section_layouts(delete_unloadable: true, dry_run: true)'
   bin/kiln_cms rpc 'KilnCMS.Release.prune_section_layouts(delete_unloadable: true)'
   ```

   Each line shows the stored `display` and `initially` as the newer
   release wrote them. Keep the output: after rolling forward, set those
   layouts again in the **Sections of** panel. A layout whose section still
   has a field is never deleted: choose its layout in the panel instead.

What the counts mean, and what can go wrong:

- **skipped (unknown type)** — layouts of a content type this release does
  not register (a removed plugin's). They are kept: the type's fields are
  still stored, and it may come back. A field of such a type also still
  counts as carrying its section.
- **failed** — a type whose fields or layouts could not be read or deleted;
  the log has a warning, `section layout sweep could not prune …`, with the
  error. The other types are still swept. The boot job ends in error on any
  failure, and Oban retries it, up to 3 attempts.
- **kept (unknown layout)** — layouts a newer release wrote, in sections no
  field is in (step 4). Not a failure: the boot job logs each at warning,
  with `delete_unloadable: true` in the message, and succeeds.
- **`This needs the running application …`** — you used `bin/kiln_cms eval`.
  Use `rpc`: each delete clears the serving node's caches of the type.

A layout someone deletes while the sweep runs is not a failure, and a field
filed under a section while the sweep runs keeps that section's layout. To
turn the boot job off, set `config :kiln_cms, :section_layout_sweep_on_boot,
false`.

### Choose how editors fill in a field

A short list of choices reads better as radio buttons than as a dropdown, a
code fits on one line, and a reference to one of a dozen records is quicker to
pick from a list than to search for. Each field can say which input the
content editor shows for it. You need the admin role.

1. Open **Fields** (`/editor/fields`). Choose **Edit** on a field, or fill in
   **Add a field** for a new one.
2. Settle the settings the choice depends on first: the **Field type**,
   **One choice** or **Several terms** for a select, **Plain text** under
   **Editing** for a text field, the single-record choice for a relationship.
   An **Editor input** group appears with a card for each input the field can
   use, the default checked, under the line *How editors fill this in. The
   type and text format of the field stay as they are.* If no such group
   appears, the field has no choice (see the table below).
3. Pick a card:

   | Field | Cards (default first) | Stored `widget` |
   |---|---|---|
   | Select, **One choice** | **Dropdown**, **Radio buttons**, **Buttons** (a row of segments) | `dropdown`, `radios`, `buttons` |
   | Select, **Several terms** | **Tags**, **Checkboxes** | `tags`, `checkboxes` |
   | Text, **Plain text** | **Several lines**, **One line** | `textarea`, `single_line` |
   | Number (integer or float) | **Number box**, **Slider** (only once the field has both a minimum and a maximum) | `number`, `slider` |
   | A relationship to one record | **Search as you type**, **Dropdown list** | `autocomplete`, `dropdown` |
   | A plugin field type that offers inputs | the plugin's own labels | the plugin's names |

   A list of numbers (**multiple**) has no choice: every item is a number box.
   Formatted (rich) text, a list of references and every other type have no
   choice. The sub-fields of a group or a flexible item, and a
   relationship's link fields, have a narrower one, below.
4. Save (**Add field** or **Save**). In the list of fields, the field's row
   now carries a badge naming its input (for example *Radio buttons*). The
   default input has no badge.
5. Open a record of that type in the editor. Under **Custom fields**, the
   field uses the input you chose.

The same field as a code interface call:

```elixir
CMS.create_field_definition!(%{
  content_type: :post, name: "mood", label: "Mood",
  field_type: :select, options: ~w(calm bright stormy), widget: "radios"
}, actor: admin)
```

`widget` is a string; leave it out (or `nil`) for the type's default. It reads
back as `widget` on a field definition in `?include=field_definitions`
([json-api.md](json-api.md)) and in the field sync file
([field-sync.md](field-sync.md)), and the schema export (`GET /api/schema`)
adds `"x-kiln-widget": "radios"` to a field whose stored input it still offers.
A field with no `widget` stored carries no annotation (the admin's default card
stores none; a code interface call that names the default stores it). In code, read the input a field
actually uses with `KilnCMS.CMS.FieldWidgets.resolve/1`, not the attribute.

What to know before relying on it:

- **Only the editor changes.** The value, its validation, its delivery and
  the API are the same whichever input is chosen, so you can switch inputs on
  a field that already holds data.
- **Checkboxes save in option order.** The editor posts the ticked boxes in
  the order they are drawn, so saving a record stores its terms in the
  field's option order, whatever order they were in before. Tags keep the
  order the editor arranges.
- **Checkboxes and new terms exclude each other.** Checkboxes draw only the
  field's options. While **Editors can add new terms** is ticked, the
  Checkboxes card is disabled (*Not while editors can add new terms.*); while
  Checkboxes is chosen, the new-terms box is disabled (*Checkboxes show only
  the options. Pick Tags as the editor input to allow new terms.*).
- **Over 50 options, the editor keeps the default.** Radio buttons, buttons
  and checkboxes draw one input per option, so on a field with more than 50
  options the editor shows the dropdown (or the tags) instead. The fields admin
  says so on those cards (*Over 50 options — the editor shows a dropdown
  instead.*). The stored choice is kept and applies again if options are
  removed.
- **Values the options no longer hold stay visible.** A stored value that is
  not among the options shows as its own radio or checkbox, already checked,
  so saving without touching the field keeps it. An optional radio group also
  has a *— None —* radio; a required one does not.
- **One line keeps line breaks.** A value that already holds a line break
  opens in the several-lines box, so saving it does not drop the breaks.
- **The reference dropdown lists what you can read.** It lists the target
  records you could find by searching (so only those the field's
  [selection](#limit-what-can-be-picked) accepts), on this site only, sorted by title and
  grouped by type when the field allows several types; *— None —* clears the
  pick. It lists at most 100 records across all target types: past that the
  editor keeps the search box and says *Too many to list — search instead.* A
  target that already has as many links as the field allows (**Each … can be
  linked from…**, `max_sources`) is listed but disabled. The current pick is always listed, as *Unavailable* when you can't
  read it. The list is read when the editor opens and again each time the
  dropdown takes focus (at most once every five seconds), so a record created
  or deleted in another tab shows up or drops out when you open the list, with
  no reload. If a re-read finds more than 100, the dropdown turns into the
  search box, as it would on load. A record you had already picked stays
  picked even if it is no longer listed, and one you create with **Add new**
  is picked straight away. Titles sort A–Z with case ignored.
- **Changing the field's settings resets the input.** A new type, switching
  to **Several terms**, **Formatted text**, or allowing new terms changes the
  cards, and a stored input the field no longer offers goes back to the
  default when you save. A write that names an input itself (a code interface
  call, a field sync import) is refused instead, with one of these messages:

| Message | Meaning |
|---|---|
| `<name> is not an editor input for this field (use one of: …)` | The field's type and settings don't offer that input. |
| `this field has no choice of editor input` | The field takes no widget at all (rich text, a list of references, most types; a sub-field or link field outside the tables below). Send `nil`. |
| `checkboxes can't take terms of their own: use tags, or turn off new terms` | `checkboxes` on a select with `allow_custom: true`. |

Why the input is an editor-only setting apart from **Editing**, and why a named input is refused rather than reset: [ADR 0048](decisions/0048-a-fields-editor-input-is-an-editor-only-string-separate-from-its-text-format.md) and [ADR 0049](decisions/0049-a-write-that-names-an-editor-input-the-field-does-not-offer-is-refused.md).

### Editor inputs on sub-fields

A sub-field of a group (**Fields in each row**), or of a flexible field's item
type (**Fields in each item**), picks its input the same way: **Edit** the
sub-field (or add one), set its type, and an **Editor input** group appears
in its form when there is a choice. Each row (or item) in the content editor
then draws that sub-field with the chosen input, with inputs of its own per
row, and the sub-field's line under its group carries a badge naming a
chosen input. A sub-field offers only what a row can draw:

| Sub-field | Cards (default first) | Stored `widget` |
|---|---|---|
| Select | **Dropdown**, **Radio buttons**, **Buttons** | `dropdown`, `radios`, `buttons` |
| Text, `format: :plain` | **Several lines**, **One line** | `textarea`, `single_line` |
| Number (integer or float) | **Number box**, **Slider** (only once the sub-field has both a minimum and a maximum) | `number`, `slider` |
| A relationship (item types only) | **Search as you type**, **Dropdown list** | `autocomplete`, `dropdown` |
| A plugin type that offers a choice | the plugin's own | the plugin's names |
| Anything else | none | `nil` |

- **A slider works per row.** It behaves as it does
  [on a field of the record](#show-a-number-as-a-slider-or-with-a-unit): a
  blank cell shows **Set a value**, which fills in the minimum of that row
  alone, and **Clear** empties it. Unlike there, **Clear** shows on a required
  sub-field too, so a row can go back to blank; saving a row that has other
  values then says the sub-field is required.
- **A dropdown in an item lists what the editor can read**, with the same
  limit of 100 records as on a field of the record; past it, the item shows
  the search box. Every item draws the whole list, so keep the dropdown for
  short lists on a field that holds many items.
- **No tags or checkboxes.** A sub-field holds one value, never a list
  (`multiple` is cleared on every sub-field), so a select sub-field is always
  **One choice**.
- **One line needs a plain-text sub-field.** A text sub-field starts as
  formatted text, which has no cards. Choose **Plain text** under **Editing** in
  its form and the **Several lines** and **One line** cards appear. Changing it
  back later [converts the stored values](#change-the-type-of-a-field).
- **A plugin type offers its own inputs**, as it does for a field of the record.
- **The schema export reports it on the row.** A chosen input is the
  `x-kiln-widget` of the sub-field's property inside the group's row (or the
  item type's member) object.
- **Older releases refuse it on import.** 1.17.x and older offer a sub-field
  no input. 1.18.x offers one for a select and plain text, but not the number
  and relationship inputs above, nor any on a link field. 1.19.x and older take
  no plugin type as a sub-field at all. A field sync file
  that carries an input the importing release doesn't offer is refused with
  *this field has no choice of editor input*. Clear the input (choose the
  default card) before exporting for such a release. An older release reading
  a stored input it doesn't offer draws the default and clears the input the
  next time the sub-field is saved.

The sub-field as a code interface call:

```elixir
CMS.create_field_definition!(%{
  group_of_id: dosages.id, name: "unit", label: "Unit",
  field_type: :select, options: ~w(g mg), widget: "buttons"
}, actor: admin)
```

### Editor inputs on a relationship's details

A link field (**Details on each connection** under a relationship) picks its
input in its own form too. Its line in the list carries the same badge.

| Link field | Cards (default first) | Stored `widget` |
|---|---|---|
| Select | **Dropdown**, **Radio buttons**, **Buttons** | `dropdown`, `radios`, `buttons` |
| Text, `format: :plain` | **One line**, **Several lines** | `single_line`, `textarea` |
| Anything else | none | `nil` |

- **The input shows on both sides.** Each connected record's row in the
  content editor draws it, and so does **Edit details** on the
  record at the other end, where the relationship has a reverse field.
- **Plain text starts on one line** (choose **Plain text** under **Editing** in
  the link field's form first), as a connection's row has always drawn
  it. A value that holds a line break opens in a several-lines box, so saving
  it does not drop the breaks.
- **A number keeps its number box**, even with a minimum and a maximum.

### Show a number as a slider or with a unit

Starting point: an integer or float custom field, and an admin account.

1. Open **Fields** (`/editor/fields`), then **Edit** the number field, or
   **Add a field** with the type **Integer** or **Float**.
2. In the **Validation** fieldset, fill in **Minimum value** and **Maximum value**. The
   slider needs both; with only one, the **Editor input** group shows no
   choice.
3. Optionally set **Step** (*How far the editor's arrows and slider move at a
   time. Not checked on save.*; left empty it is 1 for an integer and *Any
   value* for a float), **Prefix** (*Shown before the number in the editor.*)
   and **Suffix** (*Shown after the number in the editor.*).
4. In **Editor input**, pick the **Slider** card (*Drag along the range from
   the minimum to the maximum, with the value beside it.*); **Number box** is
   the default. **Save**. The row in the list of fields now reads, for
   example, *In steps of 5. Prefix $. Suffix kg.*
5. Open a record of that type. Under **Custom fields** the field is a range
   input with the value, prefix and suffix beside it. A field with no value
   shows **Set a value** and *No value yet.*: clicking the button stores the
   field's minimum, and a **Clear** button (not shown on a required field)
   empties it again.

The same field as a code interface call:

```elixir
CMS.create_field_definition!(%{
  content_type: :post, name: "dose", label: "Dose", field_type: :float,
  validation: %{"min" => 0, "max" => 100},
  step: 2.5, suffix: "mg", widget: "slider"
}, actor: admin)
```

`step`, `prefix` and `suffix` read back on a field definition in
`?include=field_definitions` ([json-api.md](json-api.md)) and in the field
sync file ([field-sync.md](field-sync.md)), `null` when unset. The schema
export adds `x-kiln-step`, `x-kiln-prefix` and `x-kiln-suffix` to a field that
sets them (absent otherwise; on a `multiple` number they describe each item),
and `"x-kiln-widget": "slider"` to a slider. They are annotations, not JSON
Schema assertions.

What to know before relying on it:

- **A blank slider field shows no slider.** A range input always has a
  value, so drawing one would fill in a field nobody set. Use **Set a value**.
- **A stored value outside the bounds shows as a number box.** Nothing is
  clamped, so saving without touching it keeps it.
- **Removing a bound drops the slider.** If the field no longer has both a
  minimum and a maximum, a stored `slider` goes back to the default when you
  save in the admin; a write that names `slider` itself is refused (see the
  messages above).

What can go wrong:

| Message (on **Step**) | Meaning |
|---|---|
| `must be a whole number on an integer field` | An integer field's step has a fraction. |
| `can't be more than the span between min and max` | The step is wider than `max` minus `min`. |
| `must be greater than 0` | Step is zero or negative. |

### Limit what can be picked

Starting point: a top-level reference field (a relationship), and a reason to
keep some records out of it (only published ones, only the writer's own, only
pages tagged "recipes"). The setting is the field definition's `selection`.
Set it in the fields admin or from code; there is no JSON:API or GraphQL write
for field definitions. The editor's picker, the dropdown widget, the reverse
field and every write path apply it (#2285). You need the admin role.

**In the fields admin.**

1. Open **Fields** (`/editor/fields`) and choose **Edit** on a relationship
   field, or add a new one with **A relationship**. Set the types it links
   to in step 1, **Which records connect**, first: the step below offers
   conditions only for those types.
2. Scroll to step 6, **Which records can be picked**. Under **Only records
   that are**, tick the states editors may pick: Draft, In review, Published,
   Archived. Ticking none offers records in any state the editor can read.
3. Optionally tick **Only records the editor created**.
4. Under **Order a blank search**, choose **Newest first** (the default) or
   **By title**. This orders the list an editor sees before typing.
5. Optionally, under **Let editors narrow the search by**, tick **Category**,
   **Tag**, or both. This adds a select beside the picker's search box so an
   editor can look through one category or tag while picking (see
   [Narrow a reference search by type, category or tag](#narrow-a-reference-search-by-type-category-or-tag)).
   It filters nothing: what the field accepts stays as the conditions below
   say. Under a ticked box, the step tells you what the picker will actually
   offer, by the same rule the picker uses:
   - If the select would list more than 500 categories (or tags), a warning
     says the picker will not show it: *This site has more than 500 tags, so
     the picker will not show the tag select.*
   - When **every** linked type names its tags in **Tagged with any of**
     (step 6), the picker offers only those tags, so the site's tag count
     doesn't matter. The warning then shows only if the named tags add up to
     more than 500 between them: *The target types name more than 500 tags
     between them, so the picker will not show the tag select.*
   - When **every** linked type pins a category in **In category**, the
     picker shows no category select, and a note under **Category** says
     *Every target type already pins a category, so this filter has nothing
     to narrow.*
6. For each linked type, under **Only *Type* records that match**, optionally
   choose tags in **Tagged with any of**, a category in **In category**, and a
   condition per custom field: **equals**, **is one of** or **is not**, then a
   value. For **is one of**, separate the values with commas. Leave a value
   empty to not filter on that field. Only plain, non-private fields are
   listed; a value on a number or yes/no field is saved as a number or a
   boolean.
7. Under **Adding new records**, **Offer “Add new” in the picker** is ticked
   by default. Untick it to have editors connect only records that already
   exist: the picker, and the reverse field on each target, then offer no
   **Add new**. It is stored as `"add_new": false` and filters nothing.
   With it ticked, optionally choose **Yes, create a new *Type*** under
   **Let editors create what they type**. See
   [Let editors create what they type](#let-editors-create-what-they-type).
8. Read the sentence at the end of the step, which restates the setting, for
   example *Editors are offered: Published Page records, tagged vegan, newest
   first.* With editor filters ticked it ends *Editors can narrow the search
   by category and tag.* (or *by category.*, *by tag.*). Then save the field (**Save**, or **Add field** for a new one).

If the server refuses a condition, the reason shows under the step and
nothing is saved. A condition naming a tag or category deleted since it was
set stays listed as "(not found)", so a save does not drop it silently;
remove it to clean up.

Untick a target type and its conditions go with it. The step lists the first
200 tags and categories by name; a field can name up to 50 tags. Changing a
relationship back to a plain value clears the selection.

**From code.**

1. Update the field definition's `selection` as an admin. In a seed or a
   release console:

   ```elixir
   CMS.update_field_definition!(
     field,
     %{
       selection: %{
         "states" => ["published"],
         "owner" => "self",
         "sort" => "title",
         "filters" => ["category", "tag"],
         "by_type" => %{
           "page" => %{
             "tags_any" => [tag_id],
             "category" => category_id,
             "fields" => %{"level" => %{"in" => ["basic", "advanced"]}}
           }
         }
       }
     },
     actor: admin
   )
   ```

   `states` is a subset of `draft`, `in_review`, `published`, `archived`;
   `owner` can only be `"self"`; `sort` is `recent` or `title`; `filters`
   is a non-empty list of `"category"` and `"tag"` with no repeats. `sort`
   and `filters` are picker settings, not conditions: they change what the
   editor sees, never what a write accepts. Under
   `by_type`, each key must be one of the field's target types. `tags_any`
   takes tag ids, `category` one category id, and `fields` maps a custom field
   name to a value, `{"in": [...]}` or `{"not_eq": value}` (only non-private
   fields with a plain value, see the errors table below; not `text`, media,
   reference, group, geolocation or link). `create` is `{"type": "<one of the
   target types>"}`. `add_new` is `false` to turn off the picker's **Add
   new** on both sides (it may not stand beside `create`), and is left out
   otherwise; it is not a condition. Conditions AND together.
2. Write a reference as usual (editor, reverse field, JSON:API, GraphQL, MCP,
   import). A target the filter rejects fails the save on that field, for
   example `“Only a draft” isn't one of the records this field accepts.`
   (or `… aren't among the records this field accepts.` for several).
3. In the editor, the picker's search and the dropdown list only the records
   the field accepts, newest first (or by title with `sort: "title"`). A
   footer in the open list names the active conditions ("Only offering: State:
   Published; Created by you"), and an empty list says why. On the target's
   own page, the reverse field offers no add control when the field would
   refuse that record, and says so. Existing connections show as before.
4. Read it back: `GET /api/schema` reports the live selection as
   `x-kiln-selection` on the field, tag and category as ids. It needs no
   credential:

   ```bash
   curl -s 'http://localhost:4000/api/schema?type=post' \
     | jq '."$defs".content_post.properties.custom_fields.properties.linked."x-kiln-selection"'
   ```

   ```json
   {
     "states": ["published"],
     "owner": "self",
     "sort": "title",
     "filters": ["category", "tag"],
     "by_type": {"page": {"tags_any": ["<tag id>"], "category": "<category id>"}}
   }
   ```

   Only the live conditions are reported: one that names a deleted tag,
   category or field is left out, and so is one on a private field, since
   the endpoint is anonymous. A field with no live condition left has no
   `x-kiln-selection`. Create-on-type is reported too, as
   `"create": {"type": "page"}`. The picker-only keys `sort` and `filters`
   are reported as stored (a field whose selection is only `filters` still
   has an `x-kiln-selection`); they describe the editor's picker and narrow
   nothing a client writes.

What to know before relying on it:

- **It governs who can be connected, not what is connected.** It is checked
  when a write **adds** a target; a target already connected is never
  re-judged, so changing the filter or editing a connected record later does
  not make the field invalid. Removing and reordering are never refused.
  Copies, translations, version restores and *Publish changes* do not
  re-judge it, and a system actor or `authorize?: false` write skips it (the
  target must still resolve). It is not an invariant over everything the
  field holds.
- **It is not an access-control mechanism.** It is field configuration, it
  binds admins too, and it only narrows what the writer can already read; it
  never lets anyone connect what they could not read. Use policies and read
  grants for access.
- **Drift is inert.** A condition naming a deleted tag, category or custom
  field, or a type that left the registry, is dropped rather than turned into
  "match nothing". Making a named field private, or retyping it to a type
  without equality, is refused while a selection names it.
- **`owner: "self"` needs a user actor.** With no user actor (an anonymous caller) it matches nothing. Through an
  API key it is the key's user.
- **`create` (create-on-type) is a shortcut, never an API feature.** See
  [Let editors create what they type](#let-editors-create-what-they-type).
- **`FieldSync` and `JoinGraduation` do not carry it.** Tag and category ids
  are per site, so field-definition sync leaves it out; `mix kiln.gen.join`
  drops it with the field.

Errors you can hit when writing the setting. In the fields admin they show
under the step; from code they are errors on `selection`. They are
translated into the current locale (in the fields admin, the admin's
language: English, Spanish or French); the table gives the English text. A malformed setting reports only the first
problem found, top-level keys before `by_type`:

| Message | Meaning |
|---|---|
| `is only for a reference field` | The field is not a top-level reference: another type, or a link or group sub-field. |
| `the selection has an unknown key, "<key>"` | A top-level key other than `states`, `owner`, `sort`, `filters`, `by_type`, `create` or `add_new`. |
| `states must be a list`, `states must be among draft, in_review, published, archived`, `states can't list a state twice` | `states` is not a list of the four states, or names one twice. |
| `owner can only be "self"` | `owner` is set to something other than `"self"`. |
| `sort must be one of recent, title` | `sort` is something else. |
| `filters can't be empty` | `filters` is `[]`. Leave the key out (in the admin, untick both boxes) to show no editor filters. |
| `filters can't list a filter twice` | `filters` names `category` or `tag` more than once. |
| `filters must be a list among category, tag` | `filters` is not a list, or names something else (`"tags"`, `"type"`). The type select needs no setting. |
| `by_type must be an object keyed by type name`, `the conditions for <type> must be an object` | `by_type`, or one type's entry in it, is not an object. |
| `the conditions for <type> have an unknown key, "<key>"` | A type's entry has a key other than `tags_any`, `category` or `fields`. |
| `tags_any can't be empty`, `tags_any can't list more than 50 ids`, `tags_any must be a list of ids` | `tags_any` is `[]`, too long, or holds something that is not a tag id. |
| `category must be one category id` | `category` is a list or not an id. |
| `fields can't name more than 10 fields`, `fields must be an object of field name and value` | Too many field conditions for one type, or `fields` is not a non-empty object. |
| `the in condition on <field> needs a list of values`, `… can't list more than 50 values`, `… takes plain values only` | An `{"in": [...]}` condition is empty, too long, or holds a list or an object. |
| `the not_eq condition on <field> takes one plain value` | A `{"not_eq": value}` condition holds a list or an object. |
| `the condition on <field> must be a plain value, an in list or a not_eq value`, `the condition on <field> must be a plain value` | A field condition is an object other than `in` or `not_eq`, or a list. |
| `create must be {"type": a target type name}`, `create needs add_new: a field that may not add new records can't create them`, `add_new must be true or false` | The `create` or `add_new` key is malformed, or `create` is set with `"add_new": false`. |
| `names <type>, which is not one of this field's target types` | A `by_type` key is a type the field does not link to. Narrowing the field's targets while a condition names a type that leaves them is refused the same way. |
| `names <type> to create, which is not one of this field's target types` | `create.type` is a type the field does not link to. |
| `names a tag for <type> that does not exist on this site` | A `tags_any` id is not one of this site's tags (`category` says "a category"). |
| `names <field>, which is not a field of <type>` | A `fields` key is not a custom field of that type. |
| `can't filter <type> by <field>, a private field` | Private fields can't be conditions: which records the picker offers would reveal their values. |
| `can't filter <type> by <field>: a <kind> field has no plain value to match` | Only `string`, `integer`, `float`, `boolean`, `date`, `datetime`, `url`, `select`, `email`, `telephone`, `color`, `slug` and `time` fields can be conditions: not `text`, media, reference, group, geolocation or a plugin type. |
| `has a value for <field> that it does not accept: it …` | The value is not one the field could store (`abc` on a number field). |
| `can't let editors create <type> records: …` | Create-on-type is on, but the filter would turn a new draft away; the reason says which condition ([below](#let-editors-create-what-they-type)). |

The guard runs the other way too: making a field private, or changing its
type to one without a plain value, while a selection names it is refused on
that field with `is used by the selection of <fields>; remove it from there
first`. A selection that can no longer be evaluated (a stored value its field
can't cast) fails a save of the record with `could not be checked against
which records it accepts — an admin should review the field's selection`.

### Narrow a reference search by type, category or tag

Starting point: you are editing a record with a relationship field, and the
search finds too many records to scan. A row of selects above the field's
search box narrows the results while you pick. Any editor who can use the
field's search gets them; there is no permission of its own.

- **Type** appears on its own whenever the field links to more than one
  content type. There is nothing to turn on.
- **Category** and **Tag** appear only on a field whose admin ticked them
  under **Let editors narrow the search by** (step 5 of
  [Limit what can be picked](#limit-what-can-be-picked)).

1. On a field with several linked types, the **All types** select is
   already above the search box. Click into the search box: the list opens,
   and the **Any category** and **Any tag** selects join it, as the field
   allows. Their options are loaded the first time you open the list.
2. Choose a type, a category or a tag. The results start over from the
   first page, limited to that choice; a screen reader announces the count
   as, for example, *3 results (filtered)*. Tags are grouped under their tag group,
   with the ungrouped ones last.
3. Type in the search box as usual. The search applies on top of the
   selects.
4. Pick a record. To go back to everything, set each select to **All
   types**, **Any category** or **Any tag**.

Changing a select does not change the record: the document is not marked as
having unsaved changes, and nothing is saved.

What to know:

- **A filter only narrows.** Your choice is added to the field's own
  selection, and the search still runs with your permissions, so it never
  finds a record the field would refuse or that you can't read.
- **Some options are left out.** When every linked type's selection pins a
  category, there is no category select (there is nothing to narrow). When
  every linked type's selection lists tags, the tag select offers only
  those tags.
- **Create-on-type pauses while a filter is set.** The *Create “name” as a
  new Type* row is not offered while any select is set, because it could
  only check the filtered results for an existing record with that title.
  **Add new *Type*** is unaffected.
- **The dropdown widget has no filters.** A field shown as a dropdown gets
  them only when it falls back to the search.
- **No filters on a field you can't add to.** A locked or full field, or a
  single reference that already holds a record, shows no search and so no
  selects.

What you might see:

| Message | Meaning |
|---|---|
| *No matches with these filters.* with a **Clear filters** button | Nothing matches the selects and your search. **Clear filters** resets every select and searches again. |
| *Too many categories to list — search by title instead.* | The site has more than 500 categories, so the category select is not shown. Tags say the same. The fields admin warns about this when the filter is ticked. |
| No **Category** or **Tag** select at all | The field does not turn it on, the site has no categories or tags, or every linked type already pins the category. |

### Let editors create what they type

Starting point: a relationship field whose editors often look for a record
that does not exist yet (an ingredient, a person, a venue). Instead of leaving
the record to create it, they can type its name and create it from the field,
the way a tags field grows. The setting is `selection.create` on the field
definition. You need the admin role to turn it on, and the editor needs the
right to create records of that type.

1. Open **Fields** (`/editor/fields`) and choose **Edit** on the
   relationship field.
2. In step 6, **Which records can be picked**, find **Let editors create what
   they type**. Choose **Yes, create a new *Type*** for the type new records
   should be (one type, even when the field links to several). A choice the
   filter above rules out is greyed out, with the reason under it.
3. Save the field (**Save**). The sentence at the end of the step now ends
   *Typing a new name offers to create a draft *Type*.*
4. As an editor, open a record of the source type and type a name into the
   field's search box. When no result is titled the same (letter case
   ignored), the list ends with **Create “name” as a new *Type***, marked
   *Draft*.
5. Choose it. Kiln creates a **draft** with that title, as the editor,
   through the type's normal create action, and connects it as a pick does;
   a screen reader hears *Created “name” as a draft and connected it.* If the
   type has required fields with no default, the **New *Type*** form opens
   instead with the title filled in: fill the rest in and choose **Create
   and connect**.
6. Save the record. The connection is saved like any other; the new record
   stays a draft until someone publishes it.

From code, the same setting is one more key in `selection`:

```elixir
CMS.update_field_definition!(
  field,
  %{selection: %{"states" => ["draft", "published"], "create" => %{"type" => "ingredient"}}},
  actor: admin
)
```

What to know before relying on it:

- **Only where a draft would be accepted.** The setting is refused (and the
  admin shows the reason) when the field's filter would turn the new draft
  away: `states` ticked without `draft`; tags or a category on that type (a
  new record has none); or a field condition that is *is one of* or *is not*
  (there is no one value to give it). **Only records the editor created** is
  fine, since the editor is the new record's author. Plain *equals*
  conditions are written onto the new record, so it passes the filter.
- **Same rights as "Add new".** The row is offered only to an editor who may
  create that type and write each field it would fill, never on a locked
  field, a full list, a single reference that already holds a record, or the
  dropdown widget. A forged or stale request for a row that is not offered
  does nothing.
- **Not through the API.** Headless clients create the record at its own
  endpoint and then connect it; a write naming a title that does not exist is
  a validation error. `GET /api/schema` reports the setting inside
  `x-kiln-selection` as a hint only. The reverse field never offers it.
- **Limits.** The row needs a name of at most 255 characters, and is not
  offered while the search has more results than one page shows (the exact
  title may be on a later page): type more of the name. The duplicate check
  sees only what the filtered search found, so a record the editor cannot
  read, or one the filter excludes, does not suppress the row. A draft stays
  if the editor abandons the unsaved change (as with "Add new"), and
  `max_sources` is judged when the change is saved.

What the editor can see go wrong:

- *You can't create this here.* The create was refused by the type's
  policies (the editor's rights changed since the field opened).
- *Give it a title.* The **New *Type*** form was submitted with an empty
  title.
- A field error from the new record, such as a required field or a unique
  value already taken, shows in the **New *Type*** form, and nothing is
  created.

### Edit related records in place

Starting point: a relationship field whose editors often fix a detail in a
connected record (a venue's address, a person's title). With this option on,
each connected record gets a card under its row instead of a trip to another
screen. You need the admin role to turn it on.

Editing happens in a card under the row. It has its own **Save**, and it
writes only that related record. The plan, with what is still to come, is
[the plan](https://github.com/The-Verscienta/kiln_cms/blob/main/docs/plans/inline-reference-editing-plan.md).

1. Open **Fields** (`/editor/fields`) and choose **Edit** on a field whose
   type is a relationship to other records. The option is only for a field of
   the record itself, not for one inside a group, a link field or a flexible
   item.
2. In step 7, **Editing the linked records**, tick **Let editors edit the
   related record here**, then **Save**.
3. As an editor, open a record of the source type. Each connected record the
   editor may change shows **Edit the record** under its row.
4. Choose it. The card shows the record's title and its plain fields (text,
   numbers, yes/no, dates, URLs, selects) as inputs, and **Open in the full
   editor**. A draft says readers do not see it yet; a published record says
   changes go to a working copy. Other fields, such as media and rich text,
   are only in the full editor, and the card says so.
5. Change a field. The chip at the bottom right of the card reads **Unsaved
   changes**, and **Discard changes** appears next to the save button.
6. Choose **Save** (labeled with the record's type, for example **Save
   Venue**), or press Enter in an input. The chip reads **Saved**. On a
   published record it reads **Saved to the working copy**: readers see the
   new text only after that record's own **Publish changes**. The row's title
   in the field follows a saved draft.
7. Choose **Hide the record** (or press Escape) to close the card. A card with
   unsaved changes does not close: save or discard first.

A record you make from the field with **Add new** opens its card straight
away, so you can fill in its other fields without leaving the page.

From code, it is one attribute on the field definition:

```elixir
CMS.update_field_definition!(field, %{edit_inline: true}, actor: admin)
```

`GET /api/schema` then reports `"x-kiln-edit-inline": true` on the field, and
the field sync file (`mix kiln.fields.export`) carries `"edit_inline": true`.

What to know before relying on it:

- **A related record is saved on its own.** The card has its own Save and its
  own status: the related record is never written through the parent form,
  and there is no one transaction for both. **Saving the parent saves the cards
  with unsaved edits first**, one at a time, each as its own write; the first
  one that fails stops the run and the parent is not saved (it keeps what you
  typed, and the cards already saved stay saved). Fix the card, then save
  again. If the card is in a field a condition hides right now, the message
  names that field, and a strip above the form offers **Discard those
  changes** (#3770). Everything else that acts on the parent does the same first: the
  workflow buttons (**Publish**, **Publish changes**, …), the change-severity
  question's **Publish**, the lost-update panel's **Publish**, and **Move to
  trash**. A card's own Save never saves the parent.
- **While the cards save, the page waits for them.** The parent's autosave
  does not fire mid-run, and text you type meanwhile is part of the parent's
  save when it comes. A second **Save** is taken as the newer click; any other
  action says *Still saving the related records. Try again when they are
  done.* The confirmation, or the error that stopped the run, ends with *Also
  saved N related records.* when any were saved. A card that is no longer on the page (its row
  left the field) no longer holds up the save; its edits went with it. If a card stopped the run, text
  waiting for the parent's autosave is autosaved again without another
  keystroke.
- **Unsaved card edits are guarded like the parent's own.** A card with
  unsaved changes turns on the editor's leave-page warning (closing the tab,
  reloading, following a link), and it stays on until every such card is saved
  or discarded. The parent's save indicator does not change, nothing is
  autosaved for the parent, and the parent's own autosave never saves a card.
  A row with unsaved card edits cannot be removed or replaced until you save
  or discard them.
- **A restore, a reload or a takeover keeps the card** (#3770, #3771).
  **Restore** on one of the parent's versions, **Reload latest** (after
  someone else saved the page) and taking over a field someone else is
  editing all leave a card open, unsaved edits included, as long as the page
  they bring still lists its record in the same field. If it doesn't and the
  card has unsaved edits, the page is left as it is, and a strip above the
  form names the fields and offers **Discard those changes**, which drops
  those cards' edits and nothing else. The steps are in
  [When a co-editor saves](working-copy.md#when-a-co-editor-saves-while-you-have-the-document-open).
- **A dropped connection closes the card** (#3972). Its unsaved edits can't be
  put back, and the page says so once it has reconnected; see
  [When your connection drops](working-copy.md#when-your-connection-drops-while-you-are-editing).
- **Draft or working copy.** A draft is updated in place. A published record
  gets `save_working_copy` with the title as `working_title`; its live text
  does not change until that record's own **Publish changes**.
- **Not in the card yet.** Fields other than the plain types above, and a
  relationship field inside the card (the card is one level deep). The title
  is read-only for a type with a title template, and the record you are
  editing never gets a card on its own field.
- **The related record's own permissions decide.** A card is offered only for a
  connected record the editor may change, checked per record (a published
  record's working copy counts). A record the editor cannot read stays
  *Unavailable* and has no card; one they can read but not change keeps its
  row and has no card. The parent field's grant (who may change *this* field)
  governs only the connection, not the related record. The server checks again
  when a card opens, and a private field the editor's read grant hides is not
  shown.
- **A cap.** At most 10 cards are open at once on the page, across all its
  fields with this option (*Close a record before opening another.*). Close
  one, in any field, to open another. A field hidden by a condition keeps its
  open cards, and they still count. A record made with **Add new** opens its
  card only while the page is under the cap.
- **A disabled parent field disables the card.** If the field is read-only
  for the editor (a read-only grant, a held list or a localization lock), the
  card opens with disabled inputs and Save, because the picker sits in a
  disabled group. The server would still accept the write under the related
  record's own policy; the interface just does not offer it.
- **Fields and conditions.** A field the editor's grant does not allow is
  read-only on the card; a private field their read grant hides is not shown;
  a field hidden by a condition is not shown or sent, and a required field
  is marked from the record's current values. The server takes only the
  card's editable fields and ignores any other key posted to it.
- **Editor only.** No API reads or writes related records through the parent.
  A headless client writes the record at its own endpoint, then connects it
  ([JSON:API](json-api.md#writing-relationships),
  [GraphQL](headless-graphql-api.md#writing-relationships)).

What the editor can see go wrong:

- *This record can no longer be opened here. It may have been deleted or its
  permissions changed.* The record was gone or no longer writable by the
  editor when the card opened.
- *Close a record before opening another.* Ten cards are already open on the
  page.
- *Still saving the related records. Try again when they are done.* You
  clicked something other than **Save** (a workflow button, **Restore**,
  **Reload latest**) while the cards were being saved
  before the parent. Wait, then click again.
- *Save or discard the changes to this record before closing it.* The card
  has unsaved edits.
- **A dropdown goes back to the record it had, and the reason shows under it.**
  You chose another record in a field shown as a dropdown, or removed a row,
  and the change was refused. The message is in the console's language, a screen
  reader reads it out once, and it goes when the next choice goes through or
  the card it is about is saved, discarded or reloaded. It is one of:
  - *Save or discard the changes to this record before removing it.* The
    current record's card has unsaved edits. Save the card or discard its
    changes, then choose again.
  - *This record has problems and was not saved. Fix them or discard the
    changes before removing it.* The card was saved and a check failed. The
    messages are under its inputs.
  - *This record could not be saved. Try again, or discard the changes before
    removing it.* The save failed on the server's side, not on what you typed.
  - *This record changed since you opened it, so your changes were not saved.
    Reload it before removing it.* It was saved somewhere else: by someone
    else, in another tab or in another card. Choose **Reload this record** in
    the card; your edits in it are dropped.
  - *You can't change this record. Discard the changes before removing it.*
    The record's own permissions refused the card's save.

  A dropdown without record cards refuses too, and says so in the same place:
  - *That record is full: N of N connected. Choose another.* It reached the
    field's `max_sources`.
  - *That record is no longer one you can choose here. Choose another.* It was
    deleted or trashed, or stopped matching what the field accepts, after the
    list was read.
  - *There are now too many records to list, so your choice was not made.* The
    field passed 100 records and shows the search from here on.
  - *This field is shared between translations and can't be changed here, so
    your choice was not made.* Change it in the source version.
  - *Your role can see this field but not change it.*
- *Save or discard the changes to the related records first.* You chose
  **Restore** or **Restore this version** on one of the parent's versions, or
  **Reload latest**, and the page it would bring no longer lists a record
  whose card has unsaved edits. The strip above the form names the fields.
  Save the card or click **Discard those changes**, then try again.
- *Couldn't save the related record “…” in “…”, which is hidden right now, so
  this record was not saved.* The card that stopped the save is in a field
  its condition hides. Change the value the condition depends on to show the
  field and fix the card, or click **Discard those changes** in the strip,
  then save again. If someone else changed that record meanwhile, discarding
  also loads their version into the card.
- *N problems on this record. Nothing was saved.* with messages under the
  inputs: the record's own validation refused the save. *Give it a title.*
  means the title was blank, which a card refuses because a blank working
  title would block that record's Publish. *You can't change this record.*
  means its permissions changed.
- **Changed by someone else**, with *Someone changed this record since you
  opened it. Nothing was overwritten.* The record was saved, published,
  unpublished or trashed since the card read it. Choose **Reload this
  record**; your edits in the card are dropped.
- **Moved to the trash or deleted**, with *This record was moved to the trash
  or deleted, so your changes to it can't be saved. Copy anything you need
  before closing it.* Someone trashed or permanently deleted the record while
  the card was open; the card hears of it at once, without a save (#3582).
  Its fields turn read-only and keep what was typed; close the card when you
  have copied it. If an admin then restores the record, the card shows
  **Restored from the trash** and offers **Reload this record**. Details:
  [If a record open in a card is trashed](trash.md#if-a-record-open-in-a-card-is-trashed).
- *is only for a reference field of the record itself*, on saving the field:
  the option was set on a sub-field.

Why a separate column and no write API: [ADR 0081](decisions/0081-an-inline-edited-related-record-is-saved-on-its-own-and-the-option-is-its-own-column-with-no-write-api.md).

### Build flexible content in the admin

A `:flexible` field holds an ordered list of items of **different kinds** (a
hero, a quote, a feature grid), each kind with its own fields. The items are
data with settings, not page layout: your theme decides how each kind looks.
You need the admin role to define one; any editor who may edit the record
fills it in. The design is in
[ADR 0065](decisions/0065-a-flexible-field-keeps-its-mixed-items-inline-and-its-item-types-are-field-definitions.md).

**Define the field and its item types (admin)**

1. Open `/editor/fields`. Under **Add a field**, keep **This field holds** on
   **A value**, tick the content types under **Content types**, and fill in
   **Label** (`Sections`) and **Machine name** (`sections`).
2. Choose **Flexible content** as the **Field type**. The form explains that
   you add the kinds once the field is saved. Optionally set **How many
   items** (**Minimum** and **Maximum**) for the whole field.
3. Click **Add field**. The new row under **Defined fields** carries an
   **Item types** panel that says "No item types yet".
4. In the panel, click **Add an item type**. Fill in **Label** (`Hero`),
   **Machine name** (filled in from the label until you change it), an
   optional **Help text** (shown in the editor's add menu), and **Most items
   of this kind** if one value should hold only so many. Click **Save item
   type**. Renaming an item type later keeps the items editors already added:
   they move to the new name.
5. Each item type shows its own **Fields in each item** panel. Click **Add a
   field**, pick the kind of value (plain values, **Address**, **Business hours** and the
   other built-in or plugin types, **Media** for one picture
   from the media library, **Reference** for a link to one record, or
   **Flexible content** for a list of its own, up to 3 levels deep), and save.
   A reference asks which types of record it **Links to** and nothing else: no
   limit on how many items may point at one record, no reverse list, and
   deleting the target leaves the link as it was. Tick **Required on
   every item** to make a value mandatory.
6. Tick **Setting** on a field that configures the item (a background, a
   width) rather than being content. A setting is stored under the item's
   `_settings`, apart from its content, and shows in the editor under a
   collapsed **Settings** heading. **Setting** is fixed once the field is
   created: to change it, add a new field and delete the old one.
7. Reorder item types with the up and down arrows beside each one (there is
   no dragging in this panel). Use **Edit** to change one, and the trash
   button to delete it.

A sub-field's **Visible when** and **Required when** conditions can read both
the item's content fields and its settings.

**Fill it in (editor)**

1. Open a record of that type. The field shows its items as cards under its
   label, with a count ("3 of 10 items" when there is a maximum).
2. Click **Add item** and pick a kind. The card is added at the end of the
   list (not after the card you last touched). A kind whose own maximum is
   reached shows "Full" and can't be picked; at the field's maximum the
   button is disabled and the field says "That's the most this field holds."
3. Fill in the card. Click its title bar to collapse or expand it. **Settings**
   at the bottom of a card is collapsed by default; its inputs are still
   saved when it is closed. A card with an error is shown expanded, with a
   "Needs attention" mark.
4. Reorder cards by dragging the handle, or with the up and down buttons
   (**Move item N up** / **Move item N down**). **Duplicate** copies a card,
   nested items included, right after it; **Remove** (the trash button) deletes it. A field with a minimum
   disables **Remove** at that minimum.
5. Save as usual. A card you added but left blank is dropped on save, since an
   untouched card is no item.

If a card says "This item's type no longer exists on this field, so it can't
be edited. Saving removes it.", its item type was deleted. The card is locked
(no editing, moving or duplicating) and only **Remove** works; its content is
not posted back, so saving drops it.

If the field shows "This field has no item types yet. An admin adds them under
Custom fields.", define at least one item type first.

**Deleting.** Deleting an item type, or a whole flexible field, asks first and
shows how many stored items go with it ("1 stored item is removed from your
content permanently. This can't be undone."). If the count changes between
the question and your click, the dialog shows the new number and asks again.
If the items can't be counted it says so. A flexible field's type can't be
changed, and no other field can become one: the **Field type** select is
disabled when editing it.

**Who may edit which items.** An editor's role can be limited to some item
types: on `/editor/team`, under **Field grants**, tick the item types beneath
the flexible field (the entry is `custom_fields.<field>.<item type>`). Those
editors may edit, add and remove items of those types and no others;
reordering needs the whole field's box. See
[Write: `field_grants` keys](granular-rbac.md#write-field_grants-keys). The
console shows such a field read-only; the limit applies to the API and to
imports.

**What can go wrong in the admin**

| You see | Meaning |
|---|---|
| "is already an item type of this field" | The machine name is taken within this flexible field. |
| "A flexible field can't be changed to another type, or the other way round. Add a new field and delete this one." | The hint beside the disabled **Field type** select when you edit a flexible field. |
| "Couldn't delete that. Check the count and try again." | The delete was refused or failed, most likely because an item was saved after the count; the dialog shows the number again, so confirm again. |
| "Couldn't delete that field: its section's layout could not be removed with it." | The flexible field was the last of its section, and that section's layout could not be deleted with it; nothing was deleted, and the dialog closes. See [If a section layout does not save](#if-a-section-layout-does-not-save). |
| "Couldn't save the new order of item types." | The reorder was not saved; try again. |

### Search a flexible field and read its history

A flexible field can be **searchable**, and its items show up item by item in a
record's version history. Both work on the stored items, so nothing changes in
how editors fill the field in.

**Make its items searchable (admin)**

1. Open `/editor/fields`. When you add the flexible field (see above), tick
   **Searchable (search indexes this value as text)** before **Add field**.
   **Names the record** is not offered for a flexible field.
2. From code, set `searchable: true` on the definition, as for any field. A
   flexible field's `names_record` is still refused.
3. Publish or save a record. The keyword search legs now find it by the text in
   its items.

What is indexed is the prose of each item, read through the definitions of its
item type, in the order of the items and, within an item, of its fields:

- the same text each sub-field would contribute at the top of a record (a
  link's label, an address's lines, the note of business hours, the values of a key-value field, and the
  strings and numbers of a plain field);
- a nested flexible field's items too, down to the depth cap;
- never an item's `_id`, `_type` or `_settings`, so a setting such as a
  background color is not searchable text;
- never a **Media** or **Reference** sub-field: what is stored there is a
  snapshot of a picture or record, which search indexes under its own record;
- an item whose type was deleted still contributes its text, by the generic
  rule (`KilnCMS.CMS.SearchableFields.default_texts/1`), which skips `_id`,
  `_type` and `_settings` of any item;
- a sub-field's own `searchable` flag is ignored and stays cleared.

Existing records pick this up as follows. Flipping the flag re-fires the type's
published documents, which recomputes their search text, and a draft catches up
on its next save. The re-fire leaves `updated_at` alone. To redo it by hand,
run `mix kiln.refire_all` (on a release,
`/app/bin/kiln_cms rpc "KilnCMS.Firing.Sweep.run()"`). Editing the
definitions of an item type does not re-index by itself: after you change which
sub-fields an item type has, run the same sweep. The semantic index's
"custom-fields" pseudo-block is built from the same text, so it follows.

**Read the history of items (editor)**

1. Open a record and the version **Compare** for two versions, or start a
   **Restore** (the restore preview lists what would change before you
   confirm).
2. Find the flexible field in the list of changed custom fields. Beside the
   usual added, removed or changed pill, it lists one row per item that was
   added, removed or changed, in the new order, each with its item type's
   label and its text before and after.
3. An item that only changed place carries a **Moved** pill and its text. Items
   that kept their place and content are not listed.

Items are matched by their `_id`, so editing an item's words reads as a change
to that item, not as one removed and one added. A stored list that is not made
of items (no `_id` and `_type` on each, or a repeated `_id`) is compared as one
value, as before. The version's `changes` and the API are unchanged: the diff is
computed when it is shown. In code, `KilnCMS.CMS.VersionDiff` adds an `items`
list to a custom-field entry: `id`, `type`, `status` (`:added`, `:removed`,
`:changed`, `:unchanged`), `moved?`, `old_index`, `new_index`, `old`, `new`
and `changed_keys` (the keys that differ; `_settings` keys read
`settings.<key>`). An entry that is not a list of items has no `items` key.
`KilnCMS.CMS.FieldDisplay.display_item/3` renders one item as text.

**What can go wrong**

| You see | Meaning |
|---|---|
| No **Searchable** box on a flexible field's form | The box is on the form for adding a field. For an existing field, set `searchable` from code. |
| "a flexible field can't be a name of the record" | `names_record` is not allowed on a flexible field. |
| A record is not found by its items' text | It has not been re-indexed: save the record, or run the sweep above. Text in a **Media** or **Reference** sub-field, and in `_settings`, is never indexed. |

### Put custom field text in the AI-readable outputs

Answer engines read two fired artifacts, the `:llm` Markdown and the `:json_ld`
node (see [geo.md](geo.md)). Neither carries a custom field unless you opt it
in. This works for a plain `:string` or `:text` field, a `:group` and a
`:flexible` field alike, so an FAQ built from flexible items can reach an
answer engine. You need the admin role. The design is in
[ADR 0082](decisions/0082-a-fields-text-reaches-the-llm-and-json-ld-artifacts-only-when-its-container-opts-in-with-deliver-llm.md).

1. Open `/editor/fields` and find the field under **Defined fields** (or add
   it). The option is only offered on a top-level text, group or flexible
   field; an item type's own sub-fields have none, because the flag lives on
   the container.
2. Click **Edit** on the field and tick **Include in AI-readable outputs**. The
   help text under it reads "Adds this field's text to the Markdown and
   structured data that answer engines read. For a group or flexible field,
   every text sub-field is included, and is public." Save. The row now shows
   an **AI-readable** badge.
3. Saving re-fires the type's published documents, so the artifacts update
   without a re-fire sweep. Open
   `/api/content/post/<slug>?surface=llm` and
   `/api/content/post/<slug>?surface=json_ld` to see the result.

For a post with an `FAQ` flexible field (one `Question and answer` item type
with `Question` and `Answer` text sub-fields) and an `Editor note` text field,
both flagged, the `:llm` artifact ends with:

```markdown
## FAQ

### Question and answer

**Question:** Why?

**Answer:** Because.

## Editor note

Read me
```

and the `:json_ld` main node gains:

```json
"hasPart": [
  {"@type": "WebPageElement", "name": "Question and answer", "text": "Why?\n\nBecause."},
  {"@type": "WebPageElement", "name": "Editor note", "text": "Read me"}
]
```

What is and is not included:

- **Only text.** `:string` and `:text` values count (rich text becomes plain
  paragraphs). Numbers, media, references and choices do not.
- **A container sends all its text.** Every text sub-field of a flagged group
  or flexible field is included, nested items too, except a sub-field marked
  **Setting** (presentation, not content). To keep one back, do not flag the
  container; there is no per-sub-field switch.
- **Order and shape.** Sections and elements follow the fields' order. In
  `:llm` a group is one `**Label:** text` line per sub-field and each flexible
  item gets a `###` heading (deeper for a nested item, `######` at most). In
  `:json_ld` a text or group field is one `WebPageElement` named by its label
  and a flexible field is one per top-level item, named by its item type, with
  nested items' text joined into it.
- **Caps.** At most 50 `hasPart` elements, and 5,000 characters per element or
  `:llm` section; longer text is cut at a word boundary and ends in `…`.
- **Left out.** Empty values, an item whose type was deleted, a private
  field, and an unpublished reference's snapshot. An Event-family type carries
  no `hasPart`, as it carries no `articleBody`.
- **Kiln's own pages do not change.** The inline JSON-LD on a served page is
  unchanged; the fired artifact is where these elements live.

**What can go wrong**

| You see | Meaning |
|---|---|
| No **Include in AI-readable outputs** checkbox | The field is not a top-level `:string`, `:text`, `:group` or `:flexible` field. Sub-fields and item types never have it. |
| "can't be included in AI-readable outputs" on save | The field is **Private**. Untick one of the two: private values are never copied into a public artifact. |
| The tick is saved but the artifact lacks the text | The field is empty on that document, or all its text sits in sub-fields marked **Setting**. A document published before you ticked it updates once the re-fire finishes. |
| Fields sync import: `unknown key(s) deliver_llm` | The importing release predates the option. See [field-sync.md](field-sync.md#what-an-older-build-refuses-in-a-new-export). |

### Define a flexible field from code

The admin screens above are the usual way in. The same model can be defined
from code or a release task, as an admin, which is useful for seeding and
tests.

What the definition rows are:

- the field: `field_type: :flexible`, owned by a content type or a dynamic
  type like any field. It is always a list, so `multiple` is forced on;
- an **item type**: a `field_type: :group` row with `flex_of_id` set to the
  field's id (and no other owner). `label`, `position` and `max_items` (how
  many items of this type one value may hold, with `min_items`) apply;
- the item type's **sub-fields**: rows with `group_of_id` set to the item type.
  A sub-field with `item_setting: true` is a **setting** (a background, a
  width): its value is stored under the item's `_settings`, not beside the
  content. Sub-fields take the types a group's do, and also `:flexible`, so an item
  can hold its own list, **3 levels deep at most**
  (`KilnCMS.CMS.FieldDefinition.max_flexible_depth/0`). They may also be a
  single `:media` or `:reference` (never a list: `multiple` is cleared). A
  reference needs `target_type` or `target_types`; its `max_sources`,
  `on_target_delete`, inverse, `selection` and link fields are cleared (an item
  reference behaves as `on_target_delete: :keep`). The value is the same
  snapshot a top-level field stores, rebuilt from the record on every write and
  masked when the reader cannot read it. Its reference edge is keyed by the
  definition path, `sections.hero.cta`.

1. As an admin, create the field, an item type, and its sub-fields:

   ```elixir
   alias KilnCMS.CMS

   sections =
     CMS.create_field_definition!(
       %{content_type: :post, name: "sections", label: "Sections", field_type: :flexible},
       actor: admin
     )

   hero =
     CMS.create_field_definition!(
       %{name: "hero", label: "Hero", field_type: :group, flex_of_id: sections.id},
       actor: admin
     )

   CMS.create_field_definition!(
     %{name: "headline", label: "Headline", field_type: :string,
       group_of_id: hero.id, required: true},
     actor: admin
   )

   CMS.create_field_definition!(
     %{name: "background", label: "Background", field_type: :select,
       options: ["dark", "light"], group_of_id: hero.id, item_setting: true},
     actor: admin
   )
   ```

   Each call returns the new definition. A mistake comes back as a normal
   `Ash.Error.Invalid` (see the table below).

2. Write items in the record's `custom_fields`, each naming its type in
   `_type`; settings go in `_settings`:

   ```elixir
   post =
     CMS.create_post!(
       %{title: "Page", slug: "page",
         custom_fields: %{"sections" => [
           %{"_type" => "hero", "headline" => "Hello",
             "_settings" => %{"background" => "dark"}}
         ]}},
       actor: admin
     )
   ```

   Read it back: `post.custom_fields["sections"]` is

   ```elixir
   [%{"_id" => "6f1c…", "_type" => "hero", "headline" => "Hello",
      "_settings" => %{"background" => "dark"}}]
   ```

   `_id` is minted when you send none and **kept** when you send back the one
   you read (a valid UUID, not repeated in the same write); send it back on
   every save so the item keeps its identity.

3. Over JSON:API, a content write takes the same `custom_fields` shape. The
   type-definitions endpoint includes a flexible field's item types:
   `?include=field_definitions.item_types` (add `.group_fields` for their
   sub-fields), down to the three flexible levels a definition may nest. They
   are also in the MCP `read_field_definitions` tool and in a
   `mix kiln.fields.export` file (`flex_of_id` names the owning field;
   `item_setting` marks a setting on a sub-field).
4. Over GraphQL, a flexible field is a `ListValue` whose `items` are
   `FlexibleItemValue`s: `id`, `type` (the item type's name), `settings` (the
   `item_setting` sub-fields) and `fields` (the rest), each a
   `CustomFieldValue`. An item whose `_type` the site no longer defines is
   left out. Read it with `fields(names: ["sections"])`; see
   [the GraphQL guide](headless-graphql-api.md#read-custom-fields-typed-by-kind).
5. In the typed export (`GET /api/schema`, `mix kiln.export.schema`, the
   `kiln-types` CLI) each flexible field is a union over its item types, told
   apart by `_type`: switch on it and keep a default branch for an item type
   added after you generated. See
   [api.md](api.md#schema-discovery-typed-clients) and
   [native-apps.md](native-apps.md).

Things to know:

- **Order and blanks.** Items keep the order sent. An item whose content is
  all blank is dropped (an untouched card is no item). Leaving the key out
  keeps the stored list; `[]` or `""` clears it.
- **At most 100 items per field**, unless the definition sets `max_items`.
  To change the default for the whole installation, set
  `config :kiln_cms, :flexible, max_items: 250` in `config/config.exs`; it is
  read at compile time, so recompile after changing it.
- **Excluded options.** A flexible field can't be `private`, `unique`, or take
  a `default`, `names_record`, or its own `visible_when` /
  `required_when`; it is not offered as a list column, an index or a
  `custom_filter` leaf (a filter on it answers only `null`). Sub-fields keep
  their own `required`, `validation` and conditions, which see the item's own
  fields and settings together. `searchable` is allowed: see
  [Search a flexible field and read its history](#search-a-flexible-field-and-read-its-history).
- **Grants.** `custom_fields.sections` grants the whole field. A grant that
  names an item type (`custom_fields.sections.hero`) is not valid yet.
- **Renaming and deleting.** Renaming a sub-field renames its key in every
  item of that type; renaming an item type rewrites each item's `_type`.
  Deleting a sub-field removes its key from every item (an item left empty is
  dropped). Deleting an item type is **refused while any record holds an item
  of it**, a live record's pending draft included; pass `purge_items?: true` to remove the items with the type:

  ```elixir
  CMS.destroy_field_definition(hero, %{purge_items?: true}, actor: admin)
  ```

  The guard check and the removal are not one step: an item saved between
  them is removed too. The removal itself runs in the destroy's own
  transaction, so the type and its items go together or not at all. Deleting
  the whole flexible field removes its item types, their
  sub-fields and every item, without the guard, as deleting a group does.
  An item saved while the removal runs is refused as changed elsewhere, not
  left behind without a type
  ([What a save meets while a field changes](#what-a-save-meets-while-a-field-changes)).
- **Copies, restores and imports.** A copy or a version restore drops an item
  whose `_type` the field no longer has, with a warning in the log. A JSON
  import fails that row instead, naming the path (`sections[2]._type`).
- **Field sync.** `mix kiln.fields.export` and `import` carry the flexible
  field, its item types (an `"item_types"` list) and their sub-fields, to the
  depth cap ([Syncing field definitions](field-sync.md#flexible-fields)).
- **No retyping.** `field_type` can't change to or from `:flexible`, from the
  admin, a field-sync import or the code interface; the update is refused. A
  sub-field of an item type can change its type, and the values in every item are
  converted ([Change the type of a field](#change-the-type-of-a-field)).

**What can go wrong**

| You see | Meaning |
|---|---|
| `is required (item types: hero, quote)` at `sections[0]._type` | An item without `_type`. |
| `"teaser" is not an item type of this field (item types: hero, quote)` at `sections[1]._type` | The type name is not one of the field's item types. |
| `is not a field of the hero item type (fields: background, headline)` | A key the item type does not declare. Settings go in `_settings`. |
| `must be a list of items` | The value was not a list (an object, a string). |
| `can have at most 3 hero items (has 4)` / `needs at least 1 hero item (has 0)` | The item type's `max_items` / `min_items`. |
| `can have at most 100 items (has 101)` | The field's own `max_items`, or the default. |
| `flexible fields nest at most 3 levels deep` | Creating a flexible sub-field or an item type one level past the cap. |
| `item types can only be added to a flexible field` / `an item type must be a group` | `flex_of_id` points at another type of field, or the item type isn't a `:group`. |
| `a flexible field can only be added to an item type` | A `:flexible` sub-field of a plain group. |
| `can't be deleted while documents hold hero items; …` | The item type guard; remove the items, or destroy with `purge_items?: true`. |
| `can't be deleted: whether documents hold hero items could not be checked; …` | The check failed (a read error, or the chain is past the cap). Try again, or destroy with `purge_items?: true`. |
| `a field can't be changed to or from a flexible field: add a new field and delete this one` | An update changing `field_type` to or from `:flexible`. |
| `an item type stays in the flexible field it was added to` / `can't change once the sub-field exists` | `flex_of_id` and `item_setting` can't change on update. |

### Delete a field of an unknown type

A field can name a field type this version of Kiln doesn't know. That
happens after a rollback, for a type a newer version added, or after a
plugin that provided the type was removed from `config :kiln_cms, :plugins`.
Kiln can't check or render such a value, so it hides the field instead of
failing (#2605):

- the content editor doesn't show it, and saving a record keeps the value
  it holds unchanged;
- delivery (`/api/content`, `/api/sync`, webhooks, static export), the
  JSON:API `type-definitions` include, the schema export and the field sync
  export leave it out;
- a private one stays hidden from readers below editor. A public one is
  still in the raw `custom_fields` of a JSON:API read, as it is in the
  reporting views;
- a computed field, or a slug or SEO pattern, that reads it sees nothing, so
  its value can change the next time the record is saved;
- a condition (**Show when**, **Required when**) that reads it stays as it
  is, and the field carrying it can still be edited and reordered. Its edit
  form shows the condition as a note with **Remove condition**, since the
  field picker can't offer the hidden field;
- a content import doesn't bring a value in under its name: the value came
  from the other site's field, so it is dropped like any field this site
  doesn't define.

You have two ways out: bring the type back (upgrade Kiln again, or reinstall
the plugin), and the field works as before with its values intact; or delete
the field. You need the admin role.

1. Open **Fields** (`/editor/fields`). Below the fields of every content
   type you see **Fields of an unknown type**. Each row shows the field's
   label, its machine name, an *unknown type* badge, and a line such as "On
   *Recipe*, of type *star_rating*." (the content type that owns it, and the
   type name as stored). A group sub-field or link field of an unknown type
   is listed here too, "On" the group or reference field it belongs to.
2. Choose **Delete** on the field. A dialog asks *Delete this field and
   the values records hold in it? This can't be undone.*
3. Click **Delete field**. You see *Field deleted.*, the row is gone, and the value is
   removed from every record of that type. The section disappears with its
   last field.

The section offers nothing but Delete, and Kiln refuses any other change to
such a field, from any client (except that renaming a field its condition
reads rewrites that condition, as it does for any field). To keep the values, back up the database
first: deleting a field can't be undone, and a field export
(`/editor/fields/export.json`) leaves these fields out.

**What can go wrong**

| You see | Meaning |
|---|---|
| *… reads this field in a condition: remove that condition first.* | Another field's condition (**Show when** or **Required when**) reads this field; the message names that field. Edit it, choose **Remove condition**, and delete again. If the field named is listed under **Fields of an unknown type**, it can't be edited: delete it first (or bring its type back), then delete this one. A field-definition destroy from code says the same: `is used in the conditions of …; remove those conditions first`. |
| *Couldn't delete that field: its section's layout could not be removed with it.* | The field was the last of its section, and that section's layout could not be deleted with it; nothing was deleted. See [If a section layout does not save](#if-a-section-layout-does-not-save). |
| *Couldn't delete that field.* | The delete was refused for another reason, or the field is already gone. Reload the page. |
| *That field can't be edited.* | The field was deleted, or its type became unknown, since the page loaded. The list reloads. |
| `is not a field type this release knows, so the field can't be changed: delete it, or upgrade Kiln or reinstall the plugin that provides it` | An update of the field from code. Only a destroy is allowed. |
| `can't be changed: its field type (…) is not one this release knows. …` | A content write (JSON:API, a code interface call) sent the field with a value other than the one stored. Leave the key out, or send back exactly the value you read. |

For developers: a read of field definitions leaves these rows out unless it
passes `context: KilnCMS.CMS.FieldDefinition.all_types_context()`, and
`KilnCMS.CMS.FieldDefinition.unknown_type?/1` tells them apart. Relationship
loads (`link_fields`, `group_fields`) stay filtered either way.

### Narrow a list field whose type stopped taking lists

A list field of a plugin's type ([Let a plugin field type take a list](#let-a-plugin-field-type-take-a-list))
can outlive the type's support for lists: a new version of the plugin may
drop `multiple?/0`, or answer `false` from it. Kiln calls such a field a
**held list** (#2680). Kiln knows the type, but not how to check a list of it, so
it keeps every stored list as it is and stops anything from changing it:

- delivery, the JSON:API and GraphQL serve the stored list unchanged
  (GraphQL as a `ListValue`);
- the content editor shows the items as text under the field's label, with
  the note *This field's type no longer takes a list, so the list is kept as
  it is and can't be edited here. An admin can change the field in Fields.*
  Saving the record keeps the list;
- a content write that leaves the field out, or sends back exactly the list
  stored, passes. Any other value is refused, including an empty list,
  `null` and a reordered list. A create that names the field is refused too;
- a restore, publishing a working copy and a duplicate carry the list. A
  content import drops it, with the same warning as for any field this site
  doesn't define;
- **Required** is not asked of it, and a searchable one stays in the search
  text;
- filtering or sorting on it is a `400`, on JSON:API, GraphQL and the MCP
  read tools alike;
- the schema export describes it as a read-only array of unconstrained items:
  `{"type": ["array", "null"], "items": {}, "readOnly": true}`;
- reordering fields, renaming a field whose condition reads it, and a field
  sync file that only changes its label all leave it a list.

You have three ways out. Install a plugin version whose type takes lists
again, and the field works as a list once more with its values intact. Or
delete the field, which deletes its values. Or make it a single-value field,
which keeps the first item of each record's list. You need the admin role
for the last two. To make it a single-value field:

1. Open **Fields** (`/editor/fields`). The field's row carries a
   **list (held)** badge. Hovering it reads *Its type no longer takes a list:
   the stored lists are kept, read-only. Edit the field to save it as a single
   value.*
2. If you want to keep the other items, back up the database first. The
   narrowing can't be undone.
3. Click **Edit** on the field. The form shows the warning *This
   field's type no longer takes a list. Saving keeps only the first item of
   each list already filled in; the other items are removed from the
   content.*
4. Click **Save**. You see *Saved.*, and the **list (held)** badge is gone.
   Every record now holds the first item of its list as stored, and a record
   whose list was empty holds no value.

The same from code is an update of the definition with the
`narrow_held_list?` argument; without it, an update keeps the field a list
whatever `multiple` it sends:

```elixir
field = KilnCMS.CMS.get_field_definition!(id, actor: admin)
KilnCMS.CMS.FieldDefinition.held_list?(field)
#=> true

{:ok, field} =
  KilnCMS.CMS.update_field_definition(field, %{narrow_held_list?: true}, actor: admin)

field.multiple
#=> false
```

**What can go wrong**

| You see | Meaning |
|---|---|
| `can't be changed: its field type (rating) no longer takes a list of values. The stored list is kept. An admin can save the field as a single value (keeping each record's first item) or delete it` | A content write (JSON:API, GraphQL, MCP, a code interface call) sent the field with a value other than the stored list. Leave the key out, or send back exactly the list you read. |
| `custom field "scores" holds lists its field type (rating) no longer takes; it can't be filtered or sorted until an admin saves it as a single value or the plugin takes lists again` | A `custom_filter`, `custom_where`, `customWhere` or `custom_sort` named the field. Every operator is refused, `null` included. |
| `it stops being a list, so each record keeps only its first item` | A field sync import (`mix kiln.fields.import` or the field sync screen) was given a file that makes the field single-valued. The change is blocked as data loss: pass `--allow-data-loss`, or tick *Allow changes that drop values records already hold*, to narrow it as the fields admin does. |

## 2. Relations that carry data

`KilnCMS.CMS.ContentLink` links any two content records by id with a named
`kind`. Each link can also carry a payload — `metadata` (a free map) and an
optional `label` — so a relation can describe *itself* (a quantity and role on a
recipe→ingredient link, substitution notes, an ordered "step N").

There are two ways to fill that payload:

- **Typed, from the admin UI** — a `:reference` custom field with link fields
  (§1, *Details on each connection*). Its edges (`kind: :reference`) carry
  each connection's link values in `metadata`, coerced against the link
  fields and copied from the snapshot's `"link"` map in the same transaction
  as the write, so the two copies cannot disagree. Don't write those edges
  yourself: they are rebuilt from the field's value on every save.
- **Free-form, in code or over the API** — a curated link (any other
  `kind`) created with `CMS.create_content_link!/2`, or through
  `POST /api/json/content-links` by anyone who may update the source record
  (see [json-api.md](json-api.md), *Writing relationships*). Its `metadata`
  is whatever map you give it; nothing declares or checks its keys.

```elixir
CMS.create_content_link!(%{
  source_id: recipe.id, target_id: ingredient.id,
  kind: :ingredient, label: "Main ingredient",
  metadata: %{"quantity_g" => 200, "role" => "main"}
}, actor: editor)
```

A headless client reads a reference field's connections through GraphQL
`references(field:)` / `referencedBy`, or the delivery API's `?expand=`, and
writes them with a `PATCH` of the list or the GraphQL `add…References` /
`remove…References` / `move…Reference` mutations
([headless-graphql-api.md](headless-graphql-api.md), [api.md](api.md)). In
Elixir, read the payload from either end via the `content_links` (outgoing)
and `incoming_links` (reverse) relationships on any content record:

```elixir
recipe = CMS.get_page!(id, load: [:content_links], actor: actor)
Enum.map(recipe.content_links, & &1.metadata)
```

**How a stored reference id is read.** A save stores each reference's `"id"`
in lower case. A value that reached `custom_fields` another way (a seed, raw
SQL, a restored backup) may hold it in upper or mixed case, and it still
names the same record: saves and their edges, reverse fields,
`on_target_delete: :clear`, the GraphQL `add…References` /
`remove…References` / `move…Reference` mutations and the relabeling of
delivered `custom_fields` all compare ids through
`KilnCMS.CMS.ReferenceSnapshots.canonical_id/1`. Only a uuid in its
36-character text form is an id; a 16-byte string, or a uuid with anything
around it such as a trailing newline, is no reference: it makes no edge and
is masked on delivery. Stored values are not rewritten, and each is served
as stored. A `custom_filter` with `eq`, `not_eq` or `in` on a reference field
takes the id in any case and matches a stored id in lower or upper case;
it stays on the GIN index by probing both forms, so a stored id in mixed
case is not matched
([#3627](https://github.com/The-Verscienta/kiln_cms/issues/3627)). Compare
stored ids in your own code through that function too, never with `==`.

The same table holds the edges of `:reference` custom fields
(`kind: :reference`), so a record's `incoming_links` include the records that
reference it; `CMS.list_backlinks/2` reads them directly. They are kept out of
`related_<type>s`, which stays editor-curated related content only. A link is
readable only by someone who may read both of its ends (editors and admins see
all of their site's).

Payload shape on the wire (JSON:API `?include=content_links`, an
`included` member of type `content_link`):

```json
{
  "type": "content_link",
  "id": "…",
  "attributes": {
    "source_id": "…", "target_id": "…",
    "kind": "reference", "field": "ingredients", "position": 0,
    "source_type": "post", "target_type": "page",
    "label": null,
    "metadata": {"quantity": 500, "role": "main"}
  }
}
```

For a worked example that puts a list of references, a link field and a
reverse field together, see [Author profiles and bylines](author-profiles.md):
an `author` type, several authors per article, and the profile's article
list.

### Rebuild the reference edges from stored values

Every save that changes a record's custom fields rewrites the `content_links`
edges of its `:reference` fields, so you never maintain them by hand. A value that reached
`custom_fields` without a save has no edge: a backup restored from before 1.1,
a raw SQL import, a field `mix kiln.join.retire` reports as unmirrored. Without
the edge, backlinks, reverse fields, a live blog's updates, `max_sources` and
the `on_target_delete` rules don't see the reference. The backfill rebuilds the top-level edges from
the stored values. It is an operator task, run from a shell on the server.

1. Pick a quiet period. A save that lands during the run can be set back to
   the position or link values its record held when the run read it, and a
   save that removes a target can get that edge back. Either lasts until the
   record's next save that changes its custom fields.
2. Run the task. In a checkout:

   ```bash
   mix kiln.links.backfill
   ```

   On a release:

   ```bash
   bin/kiln_cms eval 'KilnCMS.Release.backfill_reference_links()'
   ```

3. Read the one-line result:

   ```text
   Reference links: 12 written, 3 realigned, 1 removed.
   ```

   *Written* edges were missing, *realigned* ones had a position or link
   values that disagreed with the stored value, and *removed* ones linked a
   record to a target that its field no longer holds. Run it again: a second run prints
   `0 written, 0 realigned, 0 removed.`

It covers every organization and every content type, single references and
lists alike: a list gives one edge per element at its index in the stored
list, and a target named twice in one list keeps its last place, as a save
does. It reads the live `custom_fields` only, so a working copy's references
become edges when they are published, and trashed records keep theirs for a
restore. From Elixir, `KilnCMS.CMS.ContentLinks.Backfill.run/1` returns
`%{inserted: 12, updated: 3, deleted: 1}`.

It reads ids as a save does: a uuid in its 36-character text form, in any
case, is an id, and its edge names the target in lower case, so `ABC…` and
`abc…` in one list are one edge. Anything else, a 16-byte string or an id
with a trailing newline, is no reference and gets no edge
(`KilnCMS.CMS.ReferenceSnapshots.canonical_id/1`).

What it leaves to the next save:

- **References inside a group row or a flexible item** (edges keyed by a
  dotted path such as `visits.doctor`) are kept while their record exists,
  but not written or realigned. The record's next save that changes its custom
  fields writes them, or the `--reconcile` pass below writes them now
  ([#3357](https://github.com/The-Verscienta/kiln_cms/issues/3357)).
- **A value with no `type`** gets the field's `target_type`, not one of its
  `target_types`, and realign never changes an edge's `target_type`.
- **`max_sources`** is not checked.

On 1.5.0 to 1.12.1 this task deleted every edge of a list reference field
(and, on 1.12.1, every edge inside a group row or flexible item) without
writing them back. If you ran it on one of those releases, run it again on
1.13.0 or later to restore the top-level ones. A nested one comes back with
its record's next save that changes its custom fields (a title-only edit
does not), or at once with the `--reconcile` pass below.

#### Restore the links inside groups and flexible items

An install that ran the backfill on 1.12.1 lost the edges of references
inside group rows and flexible items, and the plain backfill never writes
them back. The `--reconcile` pass does:

1. Run it. It runs the backfill above first, then walks every org's records,
   trashed ones included, and inserts the nested edges each record's stored
   values imply, as a save would write them. In a checkout:

   ```bash
   mix kiln.links.backfill --reconcile
   ```

   On a release, against the running node (it reads field definitions, so
   `eval` can't run it):

   ```bash
   bin/kiln_cms rpc 'KilnCMS.Release.reconcile_nested_reference_links()'
   ```

2. Read the second line:

   ```text
   Nested reference links: 240 records visited, 37 written, 0 skipped (purged mid-run), 0 removed.
   ```

   It only inserts edges: it never removes or changes one, and never writes
   the records themselves (no new version, `updated_at`, webhook or re-fire).
   A second run writes 0.

The nested pass is safe beside editors' saves: each record is read under its
row lock, so a save and the pass take turns on it, and an edge someone else
wrote first is left as it is. The first pass still wants the quiet period
from step 1 above.

What can go wrong:

- Run with `bin/kiln_cms eval` instead of `rpc`, it writes nothing and
  prints *This needs the running application (its job queue, media fetching
  and caches), and this node has not started it.*, followed by the `rpc`
  form to use.
- `mix kiln.links.backfill` refuses a switch it doesn't know (a misspelled
  `--reconcil`, say) with an `OptionParser` error before it touches
  anything.

### When to use a dedicated join resource

ContentLink covers the common case with one table. When one relationship needs
a table of its own, **graduate** it to a typed Ash join resource. That is the
case when its link data is numerous or queried on its own, when it needs
indexes of its own, or when SQL should join it directly (decision D22 in
[relationships-plan.md](relationships-plan.md), R10).
`mix kiln.gen.join` turns a `:reference` field into that resource, the same
way `mix kiln.gen.content --from` promotes a dynamic type (§4).

It takes three steps, in this order. Each is its own command, because each
needs the one before it to have run:

```bash
# 1. The resource and its code interfaces, then its table.
mix kiln.gen.join recipe.ingredients
mix ash.codegen graduate_recipe_ingredients && mix ash.migrate

# 2. The copy: a migration moving the field's connections into the table.
#    A second run, so its migration sorts after step 1's.
mix kiln.gen.join recipe.ingredients --data-migration
mix ash.migrate

# 3. After the copy is deployed and checked: delete the field, its stored
#    values and its edges, so there is one source of truth.
mix kiln.join.retire recipe.ingredients --dry-run
mix kiln.join.retire recipe.ingredients
```

Steps 1 and 2 write code only. Like any Igniter task, they show the diff and
apply it when you confirm (`--dry-run` only shows it, `--yes` skips the
prompt). The resource, `KilnCMS.CMS.RecipeIngredientsLink` unless
`--module` names another, has:

- `belongs_to :source` and `belongs_to :target`, to the two content resources
  (`KilnCMS.CMS.Entry` for an admin-defined type), with foreign keys that
  delete a connection when either record is purged, unless the field refused
  its target's purge (below);
- `position`, plus one typed attribute per link field. `:string`, `:text`,
  `:url` and `:select` become `:string`; the others become `:integer`,
  `:float`, `:boolean`, `:date` or `:naive_datetime`. Each is required and
  defaulted as its link field is, and a select keeps its choices as a
  `one_of` validation;
- a `unique_connection` identity on `[:source_id, :target_id]` and an index
  on `target_id`;
- the content read rule as policies. Admins bypass. Editors read and write.
  Anyone else reads a connection only when they may read both records
  (`Checks.LinkEndsReadable`, the rule `content_links` has), and a read-only
  API key cannot write. Removing a connection is an edit of its source, not
  a hard delete of content, so editors may do it;
- code interfaces `list_/get_/create_/update_/destroy_recipe_ingredients_link`,
  plus the ordered `list_recipe_ingredients_links_from` (by source) and
  `list_recipe_ingredients_links_to` (by target).

The field's rules about its targets come with it. Step 1 prints which ones it
carried over, and how, next to the diff (`--dry-run` prints it too):

| The field had | The join resource has |
|---|---|
| `on_target_delete: :restrict` | `on_delete: :restrict` on the target's foreign key. Purging a record that something still connects to is refused first, with the field's own "can't be deleted permanently" error, and the nightly purge of old trash leaves it out, as before. |
| `on_target_delete: :clear` | `on_delete: :delete`. The connections go with the purged record, as clearing it out of each referrer did. |
| `on_target_delete: :keep` (the default) | `on_delete: :delete` as well. **This is a change.** A foreign key cannot point at nothing, so a purge deletes the connections instead of leaving broken references. Set the field to `:restrict` before graduating if purges should stay refused. |
| `max_sources: n` | `change {KilnCMS.CMS.JoinGraduation.SourceCap, max_sources: n}` on the create. It counts the target's other connections under the same advisory lock the field used, in the create's transaction, so two writers cannot both take the last slot. The refusal names the count, never the other records. |

The rules are read from the same organization's definition as the link
fields. Rows of one `bulk_create` are checked against what was committed
before it, not against each other, so connect one at a time where the cap is
tight. The copy in step 2 is not held to the cap: the edges it copies already
were.

The copy carries every connection whose two records still exist: its org,
both ends, its position and its link values. A value of the wrong JSON type
becomes `NULL`, or the link field's default. A connection to a purged record
is a broken reference, and a foreign key cannot point at nothing, so it is not
copied. The migration is safe to run twice.

`mix kiln.join.retire` checks before it deletes anything, in every
organization that defines the field, and refuses unless:

- every connection is in the join table with the same ends, position and link
  values. A connection made after the copy ran is missing; re-run the copy's
  SQL, or make it again in the new table;
- no record holds a value for the field without an edge
  (`mix kiln.links.backfill` writes the edges);
- no working copy holds an unpublished change to the field. Publish or
  discard it first.

The check and the delete run in one transaction that holds `content_links`
still, so a connection made in between waits rather than being lost. On a
release, run it against the live node:
`bin/kiln_cms rpc 'KilnCMS.Release.retire_join_field("recipe.ingredients")'`.

Two errors mean that someone was saving at the same moment. Nothing was deleted,
and the answer to both is to run the command again:

- *content that uses these fields is being saved, or another field change is
  running. Nothing was changed; try again in a moment*: the retire waits up to
  ten seconds in all for the field, then gives up.
- A Postgres `deadlock_detected` error: a save that changed a record's
  references and the retire were waiting for each other, and Postgres stopped
  the retire. It can stop the save instead, which then stores nothing and has to
  be sent again.

Before you start, know what graduation changes:

- **Readers move too.** Retiring deletes the field's value from
  `custom_fields`, the shape delivery, JSON:API, GraphQL and the fired
  artifacts serve. Point every consumer at the join resource before step 3.
- **It is project-wide.** The link fields are read from one organization's
  definition (`--org`, default the default org), and the copy and the
  retirement cover the field in every organization that defines it.
- **One target type only.** A field that links to several types (R2) is
  refused: a join table has one foreign key per end. Split it into one field
  per target type, then graduate each.
- **Promote types first.** Promoting a dynamic type (§4) moves its entries out
  of the `entries` table, and a join row's foreign key to them would go with
  them. Promote both ends before graduating the relationship.

## 3. Consumer-facing access tiers (audiences)

Editorial `role` (`:admin`/`:editor`/`:viewer`) gates **authoring**. A separate
**audience** axis gates which signed-in end-users may **read** a published
record — independent of role. See `KilnCMS.CMS.Audiences` and
[policy-matrix.md](policy-matrix.md).

- Configure the tiers: `config :kiln_cms, :audiences, [:public, :member, :premium]`
  (`:public` is always implied and must stay first). Compile-time, so the Ash
  `one_of` constraints validate statically.
- Tag content with one `audience` (default `:public`).
- Grant users audiences with the admin-only `:manage_access` action
  (`Accounts.manage_user_access/3`) — never self-service.
- The content read policy: editors/admins see everything; `:public` published
  content stays world-readable; audience-restricted published content is visible
  only to readers who belong to that audience.

Gated content **is** served on the public site (#337 Phase 2), but not by passing
an actor: the delivery reads stay `authorize?: false` with their filter as the
sole boundary, and that filter gained an `audiences` argument the controller
fills from the signed-in user. Omitting it — as every non-delivery caller does —
still yields `:public` content only.

A reader without the audience gets a **paywall teaser** rather than a 404, from a
separate read that requires a non-public audience and never selects the block
tree. Gated URLs are `private, no-store`, and the `audiences` argument is hidden
from the GraphQL schema. See [Paid memberships](memberships.md).

## 4. Dynamic content types, and promoting them (D17)

Admins define whole content types at `/editor/types` with no code deploy —
entries live on the shared generic tier (`KilnCMS.CMS.Entry`), authorable and
deliverable everywhere compiled types are (see
`docs/dynamic-content-types-plan.md`). When a dynamic type outgrows the tier
(you want its own table, typed GraphQL/JSON:API schema, per-field columns),
**promote** it:

```bash
mix kiln.gen.content --from recipe        # generate the compiled resource
mix ash.codegen add_recipes && mix ash.migrate
mix kiln.promote_data recipe              # move entries + versions + fields
```

The data move is transactional and preserves record ids, so taggings and
content links survive untouched; custom-field definitions are re-scoped to the
compiled type (the editor keeps rendering them), and the `TypeDefinition` is
archived. Type definitions are per-site: the generator reads the default
org's `recipe` unless you name another with `--org SLUG`
(`mix kiln.gen.content --from recipe --org acme`).

The plural names the type's collection interfaces (`list_recipes`) and its
public URL segment (`/recipes/<slug>`). It defaults to the name plus `s`.
With `--from` it is the dynamic type's URL segment, when that can name an
interface (a lower-case letter, then lower-case letters, digits and `_`);
otherwise it is the default, and the generator notes that the public URLs
move. `--plural` sets it for any type:

```bash
mix kiln.gen.content Story --plural stories
```

An irregular plural is written into the generated resource, so the routes
and the interfaces agree (before 1.13.0 it reached only the interfaces, and
the type served at `/storys`):

```elixir
use KilnCMS.CMS.Content, type: :story, plural: "stories"
```

The table keeps the default name, `storys`, so the `add_search_vector` line
the generator prints names that table.

Fields stay data-driven after promotion — promote an individual
field to a real attribute by hand (add the attribute, migrate the JSONB key,
drop the definition) when querying or indexing demands it.

## 5. Plugins (D18)

For everything beyond one project's content model, package your extension as
a **plugin** — compile-time OTP code with one entry module and one config
line, either in a `projects/` directory or, when it needs nothing from the core
but the [`kiln_plugin`](https://github.com/The-Verscienta/kiln_cms/blob/main/sdk/kiln_plugin/README.md) contract (blocks, field
types, spam checks, image backends), as a Hex, git or `path:` dependency
(#1909). The generator scaffolds the `projects/` shape:

```bash
mix kiln.gen.plugin Ratings --block star_rating --field stars
```

It writes `projects/ratings/plugin.ex` and registers the plugin in the
overlay's activation file, `projects/ratings/project.exs` (the core's tracked
`config/config.exs` is left alone). It creates that file, or adds the plugin
to the `:plugins` list of the one already there:

```elixir
config :kiln_cms, :plugins, [Ratings.Plugin]
```

The plugin goes live when the overlay is activated: copy that file to
`config/project.exs` in dev, or build the image with
`docker build --build-arg PROJECT=ratings`. Its `:plugins` list replaces the
core's rather than merging, so it names every plugin the site runs.

A `Kiln.Plugin` module contributes, per callback (all optional): **block
types** (`Kiln.Block` modules — they join the storage union, editor palette,
firing, search and the XLIFF translation export automatically; see
*Translation vendors — XLIFF 2.0 export/import* in
[localization workflows](localization-workflows.md) for the `translatable:` field option that decides what a translator sees),
**custom field types** (`Kiln.FieldType`
modules — admins pick them in the fields admin like any built-in; the
plugin's `cast/2` coerces + validates every content write to a JSON-native
value, and the editor renders `<input type={input_type()}
{input_attrs(definition)}>`), **admin nav items** and **admin panel
routes** (role-gated, mounted in the admin live session), **supervision
children**, and **Oban queues** (merged at boot). Content types need no
callback: build them on `KilnCMS.CMS.Content` in the plugin's own Ash domain
and register that domain in `:ash_domains`/`:content_domains` — admin CRUD,
webhooks, delivery and workers follow automatically. `mix ash.codegen` writes
their migrations and snapshots into the core's `priv/`; move them into
`projects/<name>/priv/repo/migrations/` and
`projects/<name>/priv/resource_snapshots/repo/`. The image build copies
`projects/<name>/priv/` back into `priv/` only when built with
`--build-arg PROJECT=<name>` and a `projects/<name>/project.exs` exists. In a
dev tree, copy them back before the next `mix ash.codegen`: without the
snapshots it writes create-table migrations into the core `priv/` again (see
`projects/example/README.md`).

**What a plugin block's field declarations decide since 1.13.** Two things a
block plugin may notice, with no code change needed:

- **`translatable` also decides what the visual-editing preview encodes**
  (#2770). `GET /api/visual-editing/:type/:slug` appends its invisible field
  address only to a block's plain-text prose: the fields
  `Kiln.Block.Info.translatable/1` reports as `:text` (a `:string` field
  without `translatable: false`, or any field with `translatable: true` that
  isn't `:rich_text`). Every other field comes through unchanged, so mark a
  `:string` field that holds a URL or an id `translatable: false`. A value
  that reads as a URL, path, UUID or identifier is never encoded either way
  ([visual-editing-bridge.md](visual-editing-bridge.md)). Since #3384 the
  keys named in `translatable: [...]` on an `{:array, :map}` field are
  encoded too, per item, under the same value check: the payload carries the
  list field as `field`, plus the item's position as `item` and the key as
  `key`. Leave a key out of that list when it holds an identifier the check
  can't recognise, such as a person's name used as a lookup or a readable SKU.
- **A `field :x, :rich_text` is Portable Text, checked and scrubbed** (#2768).
  A `block_tree` write (JSON:API, GraphQL, MCP) with malformed Portable Text
  in that field is a `400` naming the path under the field's own name
  (`block_tree[0].summary[0].children must be a list (got a string)` for a
  field `summary`). Restore, copy, import and other internal writes repair it
  instead, and its link `href`s are scrubbed like a core body's, so a
  `javascript:` link no longer reaches storage. It used to be stored as sent
  ([json-api.md](json-api.md#block-tree-portable-text-check),
  [ADR 0083](decisions/0083-a-portable-text-body-is-checked-against-its-published-schema-at-block-tree-and-repaired-elsewhere.md)).

**A plugin block's code samples are reachable from the keyboard since 1.16**
(#2466). Kiln adds `tabindex="0"`, `role="group"` and a translated
`aria-label` ("Code sample") to every `<pre>` in a plugin block's `:web` HTML,
in delivery, previews, `columns` cells and the fired artifact, so Tab reaches
a code sample and the arrow keys scroll it. It only adds what a tag lacks: a
`<pre>` with its own `tabindex` is left as it is, and its own `role`,
`aria-label` or `aria-labelledby` is kept. A plugin does nothing to opt in.
Artifacts fired before the upgrade keep their old HTML until each document is
re-published, or until `mix kiln.refire_all`.

<a id="filters-on-a-plugin-field-type"></a>

**Filters on a plugin field type follow its GraphQL kind.** On a field that
holds one value, `cast/2` runs on writes only, and on every stored value when a
field is [changed to the type](#change-a-type-from-code). A `custom_filter` or
`customWhere` operand on a plugin type's field is not passed through `cast/2`, because the `Kiln.FieldType` contract
does not promise that `cast/2` is deterministic. Instead, the kind
`graphql_kind/1` names decides how it compares (#2855):

- With `:int`, `:float`, `:boolean` or `:date`, an operand that is a value of
  that kind (`9`, `"9"`, `"true"`, `"2026-11-05"`) compares as that value,
  as on KilnCMS's own field of the kind. `custom_filter[score][gt]=9`
  finds a stored `10`, and `eq` and `in` match a stored JSON number.
- Anything else compares the text the client sent, as it always has: an
  operand that is not a value of the kind (`gt=ten`), the text operators
  (`contains`, `starts_with` and `ilike`, so `starts_with=1` still finds `10`),
  and every operand on a type whose kind is `:string`, `:datetime` or
  `:json`, or that has no `graphql_kind/1`. A date-time stays text because a
  plugin's stored spelling is its own. If `cast/2` tidies a text value
  (lowercases it, say), a client must filter with the stored spelling.

The console's content list follows the same kinds (#3412): a plugin field
with one of these kinds is offered under **Columns**, as a field filter and as
a field sort, as the core type it maps to (see "Filter and sort the content
list by custom fields").

A type whose `graphql_kind/1` fails is the exception: comparing its value is
refused ([below](#when-graphql_kind1-or-cast2-fails)).

No operand that was answered before is refused now. Before #2855 every
operand was compared as text, and a jsonb string sorts below every number:
on a numeric type `eq` and `in` never matched, `gt` and `gte` matched every
stored number and `lt` and `lte` none. `custom_sort` compares the stored
jsonb and always ordered numbers numerically. A stored value of another JSON
type (text left by a change of type made before #3881, say) never fails a read.

The built-in format types (`email`, `color`, `telephone`, `time`, `slug`)
go further than text: their `eq`,
`not_eq` and `in` operands also match as a save would store them
([json-api.md](json-api.md) → "Custom fields"). A value that is an object or
a list reaches your `cast/2` unchanged, as before: refusing it there, with
`{:error, message}`, is your type's decision. Two exceptions, for a type that
takes lists ([Let a plugin field type take a list](#let-a-plugin-field-type-take-a-list)):
on a list field each operand **is** passed through `cast/2`, as each stored
item was; and a single field of such a type keeps the first item of a list
sent to it, as a core scalar does, so your `cast/2` sees that item.

**Choosing a field type's GraphQL kind.** The GraphQL API serves every custom
field through typed readers ([headless-graphql-api.md](headless-graphql-api.md#read-custom-fields-typed-by-kind)).
A plugin `Kiln.FieldType` whose stored value is a plain scalar can say which
one by implementing the optional `graphql_kind/1` (from `kiln_plugin` 1.4,
`{:kiln_plugin, "~> 1.4"}`):

```elixir
@impl Kiln.FieldType
def graphql_kind(_definition), do: :int   # a star rating stored as an integer
```

The answer is `:string`, `:int`, `:float`, `:boolean`, `:date`, `:datetime` or
`:json`. A plugin cannot add a composite kind (the built-in `geolocation` has
its own `GeolocationValue`). Leave it out for a map, a list or any mixed shape: a type with no
`graphql_kind/1` (or compiled against an older SDK) is served as a
`JsonValue`, and a `multiple` field is always a `ListValue` of its kind. An
unrecognised answer is also treated as `:json`. The kinds are fixed in the
core, so this is a choice among them, not a way to add a GraphQL type. One
that raises is a fault in the plugin, handled as below.

<a id="when-graphql_kind1-or-cast2-fails"></a>

**When `graphql_kind/1` or `cast/2` fails on a read.** Kiln runs both on reads,
so a callback that raises, throws or exits does not fail the read (#3884). Fix
the plugin; until then this is what a client gets.

If `graphql_kind/1` fails for a field, Kiln can't tell whether the stored value
is a number or text, so it refuses to compare it rather than answer with the
wrong records:

- `eq` (a bare value included), `not_eq`, `in`, `gt`, `gte`, `lt` and `lte` in
  `custom_filter` are a `400` over JSON:API, and an entry in `errors` for
  GraphQL's `customFilter`:

  ```
  GET /api/json/posts?custom_filter[score][gt]=9
  ```

  ```
  custom field "score" can't be compared by value: its field type failed to say what kind of value it holds
  ```

- `null`, `contains`, `starts_with`, `ilike` and `custom_sort` work as before:
  none of them needs the kind.
- `customWhere` refuses the field, as it does a type of kind `:json`: *custom
  field "score" has kind json, which customWhere does not support; use
  customFilter*.
- On a **list** field, an operand your `cast/2` accepts still matches, because it
  is compared as the item was stored. One your `cast/2` refuses gets the message
  above. `count` and `null` work.
- GraphQL serves the value (or each item of a list) as a `JsonValue`, the
  schema export gives it the GraphQL kind `json`, and the console's content list doesn't offer the field
  as a column, a filter or a sort.
- The log has one warning per module on each node, until the node restarts:
  `Ratings.FieldTypes.Stars.graphql_kind/1 raised RuntimeError; its fields have
  no kind: …`. It names the exception, never its message.

If `cast/2` fails on a filter operand of a **list** field, or returns something
other than `{:ok, value}` or `{:error, message}`, that filter is refused the
same way, and nothing is logged:

```
custom field "tags" can't be compared with this value: its field type failed to read it
```

A **write** is not protected: the exception is not caught, so the save fails
and nothing is stored. Return `{:error, message}` from `cast/2` for a value you
refuse; the message is what the editor or the API client sees.

**Offering a choice of editor input.** A plugin `Kiln.FieldType` that can be
edited in more than one way lists those ways with the optional `widgets/1`
(from `kiln_plugin` 1.4, `{:kiln_plugin, "~> 1.4"}`), the default first. The
fields admin offers them as the field's **Editor input** cards (see
[Choose how editors fill in a field](#choose-how-editors-fill-in-a-field)) and
stores the pick as a string in the definition's `widget`. Only the editor
reads it, so the type renders the difference itself, by asking
`Kiln.FieldType.widget/2` inside `input_attrs/1`, `input_parts/1` or
`input_hook/1`:

```elixir
@impl Kiln.FieldType
def widgets(_definition), do: [:number, {:stars, "Stars"}]

@impl Kiln.FieldType
def input_attrs(definition) do
  case Kiln.FieldType.widget(definition, __MODULE__) do
    "stars" -> %{min: 1, max: 5, "data-widget": "stars"}
    _number -> %{min: 1, max: 5}
  end
end
```

- An entry is a machine-name atom (lowercase letters, digits and
  underscores, starting with a letter) or `{name, "Label"}`. A name without a
  label is shown humanized (`:number` → *Number*). Fewer than two entries
  offer no choice.
- `widgets/1` receives the whole definition as the write would store it,
  every setting included (`name`, `required`, `validation`, …). The **Editor
  input** cards ask with the same definition, the admin's unsaved settings
  laid over the stored ones, so the page offers exactly the inputs the save
  accepts, and the cards follow the form as it is edited (#2883). A pick the
  settings stop offering drops back to the default on the page; one sent
  through the API is refused. A `multiple` field never asks: it uses the
  generic list input.
- `use Kiln.FieldType` does not define it: the host checks whether the module
  exports it, and a default would have every type claim a choice.
- `input_type/0` takes no definition, so a widget cannot change the input's
  HTML `type`; vary its attributes, parts or hook instead.
- The host never lets a plugin fail a save or the editor: a `widgets/1` that
  raises offers no choice, and a malformed or repeated entry is dropped.
  `mix kiln.plugins.doctor` names both.
- `cast/2`, storage and delivery are the same whichever widget is chosen. A
  widget a later version of the plugin stops offering falls back to the
  first, and the stored name is cleared the next time an admin saves the
  field.

**Removing a plugin that provides a field type.** The fields that use its
type stay in the database, and their values stay on every record. Kiln hides
them: the editor, fired delivery and the exports leave them out (the
JSON:API's raw `custom_fields` still returns a public one), and the Fields
screen lists them under **Fields of an unknown type** with only a Delete.
Reinstall the plugin and they work again; delete them (which deletes their
values) if they are gone for good. See
[Delete a field of an unknown type](#delete-a-field-of-an-unknown-type).
Renaming a type's `name/0` has the same effect, since the stored type is the
name.

**Full-text search needs one migration per type.** The `:search` action
filters on a trigger-maintained `search_vector` column that is not an Ash
attribute, so `mix ash.codegen` never creates it. After the migration that
creates the table, add one calling `KilnCMS.Migrations.add_search_vector/1`
(see its moduledoc for the template; `mix kiln.gen.content` prints it too).

Run `mix kiln.search.check` against a migrated database — it is a CI gate, and
it names every content table missing the column, trigger or index along with
the migration that closes the gap. Skipping it is not confined to the new type:
a global search sweeps every registered type, so one missing column used to
take the search page, the editor palette and the search API down for *every*
query (#295). That leg is now contained — the misconfigured type answers from
its fuzzy/semantic legs and logs an error naming the migration — but the gate
is what keeps it from shipping at all.

`mix kiln.plugins.doctor` (also part of precommit) verifies an install:
domains registered, no block/field-type/queue collisions, well-formed paths.
`Example.Plugin` in `projects/example` is the reference — a small catalog
domain, a block and a field type declared on the contract. A real deployment's
plugin lives in its own downstream repo and is overlaid onto `projects/` at
image-build time (see projects/README.md for the overlay pattern).

### Let a plugin field type take a list

A core number or date field can hold a list
([Make a field hold a list of values](#make-a-field-hold-a-list-of-values)).
From `kiln_plugin` 1.6 a plugin's `Kiln.FieldType` can opt into the same
(#2680): its fields get the **A list** choice in the fields admin, and a list
of them is written, edited, filtered and exported like a core list. This
walk-through starts from a plugin with a working single-value field type and
ends with a list field of it in the editor. Writing the type is a
developer's job; making a field a list needs the admin role.

1. **Opt in, in the type's module.** Define `multiple?/0` to return `true`.
   Define `unique_items?/0` to return `true` as well if a repeated item means
   nothing (tags, codes); leave it out to keep repeats (scores, quantities).

   ```elixir
   defmodule Ratings.FieldTypes.Tag do
     use Kiln.FieldType

     @impl Kiln.FieldType
     def multiple?, do: true

     @impl Kiln.FieldType
     def unique_items?, do: true

     @impl Kiln.FieldType
     def graphql_kind(_definition), do: :string

     @impl Kiln.FieldType
     def json_schema(_definition), do: %{"type" => "string", "maxLength" => 40}

     @impl Kiln.FieldType
     def cast(value, _definition) when is_binary(value) do
       tag = value |> String.trim() |> String.downcase()

       cond do
         tag == "" -> {:error, "must not be blank"}
         String.length(tag) > 40 -> {:error, "must be at most 40 characters"}
         true -> {:ok, tag}
       end
     end

     def cast(_value, _definition), do: {:error, "must be a tag"}
   end
   ```

   Both callbacks are optional and `use Kiln.FieldType` does not define them,
   so a type without them holds one value, as before.
2. **Require the SDK that has them.** A plugin installed as a dependency
   declares `{:kiln_plugin, "~> 1.6"}` in its `mix.exs`.
3. **Run `mix kiln.plugins.doctor`.** It ends with `N plugin(s) OK: …` when
   the type can hold a list. It fails on a `multiple?/0` or `unique_items?/0`
   that answers something other than `true` or `false` or raises, on a type
   whose `input_parts/1` is not `[]` for some editor input it offers, on a
   `cast/2` that turns a sample value into anything but one string or number,
   and on a type the host's own check leaves single-valued. It prints a
   `note:` line, without failing, for `unique_items?/0` without
   `multiple?/0`, and for a list type that has an `input_hook/1`.
4. **Build and deploy Kiln with the plugin.** Kiln reads the two answers when
   it compiles, not per request, so the type takes lists only in a build
   made after the change.
5. **Make a field a list.** In **Fields** (`/editor/fields`), add a field of
   the type, or edit one. A **Holds** choice appears with **One value** and
   **A list**; choose **A list**, fill in the item bounds if you want them,
   and save. The field's row carries a **list** badge. A single-value field
   made a list wraps each stored value in a one-item list.
6. **Fill it in.** In the content editor each item is the type's own input,
   with its `input_type/0` and `input_attrs/1`. Type a value and press Enter;
   pasting several lines adds one item per line. Save, and the record stores
   the items in screen order.

A write of the list, and what it stores:

```elixir
CMS.update_post!(post, %{custom_fields: %{"tags" => ["Red", "red ", "Blue"]}},
  actor: editor
).custom_fields["tags"]
#=> ["red", "blue"]
```

The rules a list of a plugin type follows:

- **`cast/2` runs once per item**, with a definition whose `multiple` is
  `false`, so it casts one value exactly as for a single field. Blank items
  drop out first, and on every write a string item is split on its line
  breaks, as for core lists: `["a\nb"]` stores two items. A type whose single
  value may contain a line break should not take lists.
- **An item must cast to one string or one number.** Any other result (a
  map, a list, a boolean) refuses the whole write, and Kiln logs a warning
  naming your `cast/2` once per type.
- **The type must be a scalar.** `input_parts/1` must be `[]`; a composite
  value is a repeating `:group`'s job. A type whose `input_parts/1` returns
  parts, or raises on the bare definition Kiln checks it with, stays
  single-valued.
- **Repeats** are kept unless `unique_items?/0` is `true`; then an item equal
  to one before it after `cast/2` is dropped, and the schema export marks the
  array `uniqueItems`.
- **The schema and the GraphQL kind describe one item.** Kiln wraps
  `json_schema/1` in an array, taking `null` out of the item, and serves a
  `ListValue` of the `graphql_kind/1` kind. With no `graphql_kind/1` the
  items are `JsonValue`s, and GraphQL's `customWhere` refuses the field
  (`custom field "scores": customWhere does not support a list of json
  values; use customFilter`).
- **Filtering** takes the list operators (`eq`, `not_eq`, `in`, `has`,
  `has_all`, `has_none`, `count`, `null`), each operand passed through
  `cast/2`, so `custom_filter[tags]=RED` finds `red`. An operand your `cast/2`
  raises on is refused
  ([When it fails](#when-graphql_kind1-or-cast2-fails)). Comparing items and
  sorting are refused, as on any list
  ([Lists of values](json-api.md#lists-of-values)).
- **The editor** doesn't attach `input_hook/1` to a list field's item
  inputs, and doesn't offer the type's `widgets/1`: the list input is
  Kiln's own. A `date`, `datetime-local`, `time`, `color`, `month` or `week`
  `input_type/0` adds an item by Enter or **Add** and doesn't split pasted
  lines.
- **The content list** offers the field under **Columns** and in the **Field
  conditions**, single or list, when the type's `graphql_kind/1` is a scalar it
  can filter; see
  [Show custom fields on the content list](#show-custom-fields-on-the-content-list).
- **A single field of the type** sent a list keeps its first non-blank item,
  as a core scalar does, and is refused an empty list (`must be a single
  value, not an object or a list`).

**Turning lists off again.** A later version of the plugin that drops
`multiple?/0` loses no data. Existing list fields of the type become
[held lists](#narrow-a-list-field-whose-type-stopped-taking-lists): their
stored lists are kept and served, but can't be changed until an admin saves
the field as a single value or deletes it. Plugin fields of a type that
never took lists stay single-valued as before: a field sync file or a code
update that asks for `multiple: true` on one is cleared.

**What can go wrong**

| You see | Meaning |
|---|---|
| No **Holds** choice for the type in the fields admin | The build doesn't have the change, or the type isn't list-capable. Run `mix kiln.plugins.doctor`, then rebuild. A link field or a group sub-field never takes a list. |
| `item 2 must be one value: the field type returned %{…}` | Your `cast/2` returned a map or a list for the second item. Return one string or number per item. |
| `item 2 must be at most 40 characters` | Your `cast/2` refused the second item, counted as the list is stored: from 1, blanks left out, and repeats too when `unique_items?/0` is `true`. The rest of the message is yours. |
| `must be a list of values (got …)` | An item sent was an object, a boolean or a list. |
| `custom field "tags" (a list) is not sortable` | A `custom_sort` named a list field. |
| `custom field "scores": customWhere does not support a list of json values; use customFilter` | The type has no `graphql_kind/1`, or it raises. Filter the list with `customFilter`. |
| `custom field "tags" can't be compared with this value: its field type failed to read it` | Your `cast/2` raised, threw or returned neither `{:ok, value}` nor `{:error, message}` for a filter operand. |
| `custom field "tags" can't be compared by value: its field type failed to say what kind of value it holds` | Your `graphql_kind/1` raised or threw, and your `cast/2` did not accept the operand. |

## 6. Nested layout: columns (#335)

Every core block is a **leaf** except one. [`KilnCMS.Blocks.Columns`](../lib/kiln_cms/blocks/columns.ex)
is a **container**: it holds child blocks, turning the otherwise-flat block list
into a shallow tree — the first-party answer to visual page building's one
genuine gap (drag-reorder and the block palette were already shipped).

**Stored shape** (jsonb, string keys):

```elixir
%{
  "_type"  => "columns",
  "layout" => "1-1",            # width-ratio preset: 1-1 | 1-2 | 2-1 | 1-1-1 | 1-2-1 | 1-1-1-1
  "gap"    => "md",             # none | sm | md | lg (optional)
  "columns" => [
    %{"blocks" => [<child block map>, ...]},   # each child is a normal typed block map
    %{"blocks" => [<child block map>, ...]}
  ]
}
```

Children are stored as **raw block maps**, not as a first-class `Ash.Type.Union`
member — a block whose field is the union that lists it would be a compile-time
cycle. They're typed lazily at render time (via `KilnCMS.CMS.TypedBlocks`), so:

- **Rendering, search text, JSON/JSON-LD, and reference extraction** all recurse
  through the *same* typed serializers a top-level block uses. A nested
  `image`/`rich_text`/`form` behaves exactly as it would at the top level
  (media enrichment, sanitization, schema.org nodes, ref edges — all recurse).
- **Backward compatibility is trivial**: a document with no `columns` block never
  gains a nesting level, so the upcaster leaves flat documents byte-for-byte
  untouched. (A stored block in the old flat, pre-typed shape — a write shape
  1.0 refuses — whose `type` is `columns` is read as a typed `Columns`, children
  and all, since #1537.)
- **Nesting composes** (a column may itself hold a `columns` block); a depth
  guard on cast bounds hostile input, and the admin editor caps nesting well
  below it.

**Editing.** The admin block editor renders a nested per-column drag-and-drop
area (the `NestedBlockSortable` JS hook — children move within *and across* a
block's columns) with a per-column "add block" palette and a layout picker. The
children live in LiveView socket state (a `{:array, :map}` field isn't an
AshPhoenix sub-form) and are re-injected into the form params on every
validate/save, so the live preview and the write stay in sync. The in-context
on-page editor renders columns with their nested children in place (read-only
there — structural nested edits belong to the full editor).

## 7. Reusable content fragments (#479)

*Define once, embed everywhere* — the Regular Labs / WP reusable-block /
Contentful-reference idea. A shared banner, CTA or notice is authored as one
document and embedded on many pages; edit the fragment, every page carrying it
updates.

```elixir
%{
  "_type" => "fragment",
  "ref"   => %{"type" => "page", "id" => "<uuid>"},   # the reference
  "label" => "Newsletter CTA"                          # editor-only, never rendered
}
```

### It is inlined, not rendered

[`KilnCMS.CMS.Fragments.expand/3`](../lib/kiln_cms/cms/fragments.ex) replaces the
block with the target's own block tree **before any surface renderer runs** —
decision A3 ("resolve/embed at fire time") taken literally. That is why one
small module buys the whole feature: all four fired surfaces (`:web`, `:json`,
`:llm`, `:json_ld`) see one flat tree and need no knowledge of fragments at all.

It runs in three places: `Firing.Engine.fire/2` (so artifacts carry the
resolved body), the content editor's Preview tab, and
[`KilnCMSWeb.BlockViews.document_view_blocks/3`](../lib/kiln_cms_web/block_views.ex),
which every surface that renders a document's block tree live goes through:
HTML delivery (`KilnCMSWeb.ContentController`, which renders from the block
tree rather than from an artifact), the pop-out preview, a shared preview
link, a release preview link, the in-context editor's read-only blocks, and the
updates the content editor and the presentation console push to open
previews. `KilnCMSWeb.BlockComponents.view_blocks/1` never expands a fragment
(it has no org or audience to resolve one with) and renders an unexpanded one
as nothing, so a new surface that skips `document_view_blocks/3` shows every
fragment as a gap (#2767).

The editor's SEO and readability panel scores the expanded tree too, and each
fire recomputes the `search_text` column from it (#910). **Not** reached yet:
the other write-time derivations (block embeddings, `word_count`,
`reading_time_minutes`) run over the raw tree, so fragment text doesn't count
towards reading time — expanding there means making a write depend on a read.

### The re-fire wave already existed

`ref` is a DSL `:reference` field, which
[`KilnCMS.Firing.References`](../lib/kiln_cms/firing/references.ex) already
extracts into a `ReferenceEdge` — so publishing a fragment re-fires every
document embedding it, with **no new machinery**. That is also the one ordering
constraint in the feature: expansion must run *after* the edge rebuild, which
reads the raw tree. Expand first and the fragment block is gone, the edge with
it, and the feature silently degrades to a one-shot copy.

### Failing closed

A target that is missing, unpublished, archived, trashed, in another org, or
gated to an audience the reader doesn't hold expands to **nothing**. A fragment
is a pointer; a pointer to something the caller may not see has no safe
rendering, and a placeholder would leak its existence.

`:audiences` **widens** on top of `:public`, the same way `public_by_slug`
treats it — an anonymous reader arrives with `[]`, which means "public content
only", not "nothing at all".

A fired artifact is expanded with its **host document's own** audience and
nothing wider. Every artifact consumer — the headless artifact endpoint, the
feeds, static export, the newsletter — resolves the host through a
`:public`-only filter and then serves the body verbatim, so an artifact
carrying content stricter than its host would hand a gated body to anonymous
callers on all four. The rule is: an artifact is never more permissive than the
document carrying it.

Previews follow the artifact's rule, not the viewer's: the editor's Preview tab
and pop-out, a shared preview link, a release preview and the in-context editor
all expand at the document's **saved** audience (`Engine.host_audiences/1`, the
default of `document_view_blocks/3`), so no preview shows text the published
page won't have. A guest holding a preview link to a `:member` page sees its
`:member` fragments, because the published page shows them to its readers; a
`:public` page shows the guest none. An audience changed in the editor but not
yet saved does not count until it is saved. Live delivery passes the
**reader's** audiences instead (`audiences:`), as it did before.

A release preview resolves a fragment whose target is in the same release as
the release will leave it — the release's version of the target, or nothing
when the release takes it down — through `Fragments.expand/3`'s `:overlay`
option; any other target resolves as published now (#3289).

Because an HTML payload can now embed another document's body, the re-fire wave
also busts each referrer's **delivery** cache, not just its artifact — that
cache is keyed on the referrer's own slug, which nothing else touches when the
target changes.

### Cycles and depth

Fragments nest, so expansion recurses — and a cycle would not terminate. Two
bounds, both needed:

* an **ancestry set**, so `A → B → A` inlines each body once and stops.
  Ancestry rather than a global seen-set, because the same fragment legitimately
  appearing twice on a page must render twice;
* a **depth cap** (`Fragments.max_depth/0`), so a long non-cyclic chain can't
  fan a page out without limit.

Both live at expansion time rather than at write time: a cycle needs two
documents pointing at each other, and either write is individually fine. The
ancestry is seeded with the *host* document, so a page embedding itself doesn't
inline its own body once before the guard catches the loop a level down.

Depth bounds depth, not breadth — a host with B fragments whose targets each
have B more would cost `B + B² + B³` reads. So targets are **memoized per
expansion** (the same fragment twice is one query) and each expansion has a
**fetch budget** (`Fragments.max_fetches/0`), past which further fragments
expand to nothing. An anonymous page render is not where you discover how many
documents an editor chained together.

Fetches are not the cost that matters, though, and on their own those two
bounds do not hold (#917). The memo returns a cached target *without* spending
a fetch, and inlining re-runs the expansion over that target's whole tree at
every occurrence — so the **emitted** tree still grows as `B^(depth+1)` while
the fetch budget counts only distinct targets. Three chained pages holding 200
fragment blocks each spend 3 of 64 fetches and emit eight million blocks, from
an anonymous `GET`. So the load-bearing bound is `Fragments.max_nodes/0`,
charged against blocks produced by inlining, checked on the way in and charged
as each inline returns. Only inlined blocks count — a legitimately long page is
not what this bounds.

### Withdrawing a fragment

Unpublishing, archiving or deleting a fragment **re-fires everything that
embeds it**. That has to be explicit, because a referrer inlines its target at
fire time: the fragment's body is sitting inside every referrer's `:web`,
`:json`, `:llm` and `:json_ld` artifact, and purging the fragment's own
artifacts does nothing about those. The re-fire wave was originally wired to
the publish path only, so a withdrawn fragment kept being served by every page
embedding it — to anonymous callers, through feeds, static export and the
newsletter (#917). `Changes.DeleteArtifacts` now enqueues the same wave the
publish path does. A wave that a withdrawal started drops each embedding page
from the cache of every node; one from an ordinary edit does so only on the node
that runs the job.

### Point-in-time reads

A historical read (`as_of`) resolves each fragment to the body its target
carried **at that instant**, via `PointInTime.snapshot_state/4`, not to its
current published body. Otherwise the one endpoint whose promise is "what did
this say on…" answered with today's fragment — or with an empty body where the
content was, if the target had since been withdrawn. A target that was not
published then expands to nothing, exactly as an unpublished one does live.

A historical read is **no more permissive** than a live one: it re-applies the
audience filter and the dynamic-type scope against the values that were live at
`as_of`. That is not optional — `?as_of=` reaches this path from the
unauthenticated `:api` route, and the response is served
`cache-control: public, max-age=300`, so skipping the audience check would let
anyone append `?as_of=` to a public URL and have a CDN cache the body of a
`:member` fragment embedded in it. A replayed state with no `audience` at all
fails closed. Hard-purged targets are excluded by the same `still_exists?/3`
check `index/4` uses, so erased content is not re-exposed through a referrer.

### Authoring

The editor's fragment block is a single `<select>` of published documents —
published-only, because a fragment pointing at a draft renders nothing, and a
picker whose choices silently don't appear is worse than no picker. Any content
type can be a fragment; a non-routable "Fragment" type is a natural home for
shared banners but is not required.
