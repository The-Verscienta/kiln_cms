# KilnCMS Unreleased — full release notes

The long-form entries behind the Unreleased section of
[CHANGELOG.md](../../CHANGELOG.md), as they were written when each change
merged. `CHANGELOG.md` carries the one-line summary of each; this file
carries the reasoning.

## Fixed

<a id="search-floor-nearest-chunk"></a>

- **A judged any-term hit is measured by its nearest section, whichever legs returned it (#3646).** With `:keyword_any` (or `:fuzzy`) in `semantic_floor_legs`, the relevance floor reads a lexical hit's nearest block and chunk distances so a long document whose matching passage sits past the embedding window is not judged by its head alone (#1936). It did that only for a hit no semantic leg returned. A hit the document leg also returned was judged by its head distance plus whatever the block leg kept in its top 50 documents, so a page with a far head and a near late chunk was dropped whenever 50 other documents' sections sat nearer the query.
  - `judged_distances/2` in `KilnCMS.Search` now reads block and chunk distances for every judged lexical hit; the document's own distance is still read only for a hit no semantic leg measured.
  - Cost: one read per grain (blocks, chunks) on the document-id index, filtered to the judged lexical hits, timed in the section's `:fuse`. With the default floor legs every judged hit is semantic-only and nothing extra runs.
  - No migration, config or API change.

<a id="editor-typed-field-shape"></a>

- **A map or list in a number, date, select, people or plugin-typed custom field no longer crashes the content editor (#3687).** #3643 read such a value as empty in string, text and URL custom fields only. Every other single-valued field the editor draws as one scalar control still put it in the input's `value=` (or `to_string/1` for a select or people picker), and the editor's LiveView crashed for that user. v1.15.0 shipped this as a known issue.
  - The rule is now the input's shape, not a list of types: `KilnCMSWeb.ContentEditor.StringParams.scalar_input?/1` is true for a single-valued core scalar (`:string`, `:text`, `:url`, `:integer`, `:float`, `:boolean`, `:date`, `:datetime`, `:select`, `:user`) and for any `Kiln.FieldType`, built-in or plugin, with no composite parts, except `:json` and `:key_value`, whose inputs render a structure as text. A plugin type added later is covered without a change here.
  - A posted map or list in such a field becomes `nil` in `validate` and `save`, as #3643 does for strings. This also keeps a plugin type's `cast/2` from being handed a map it may not expect.
  - A stored one (raw SQL, an old backup, a field whose type changed from `:json`) never passed the save-time checks, so the panel and group and flexible cells draw it as empty through `StringParams.input_value/2`. The stored value is untouched until the record is saved.
  - Composite types (`:range`, `:address`, `:geolocation`, …), `:json`, `:key_value`, `:media`, `:group`, `:flexible` and every `multiple` field keep the structure they post.
