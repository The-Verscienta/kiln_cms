# Changelog — kiln_plugin

Versions follow [Semantic Versioning](https://semver.org/spec/v2.0.0.html),
read for a plugin contract:

- **major** — a callback, DSL option or return shape a plugin relies on was
  renamed, removed or changed meaning. Only ever alongside a KilnCMS major.
- **minor** — something was added (a callback with a default, a DSL option, a
  helper). A plugin that uses the addition should require at least that
  minor (`{:kiln_plugin, "~> 1.1"}`).
- **patch** — fixes only.

Releases are tagged `kiln_plugin-vX.Y.Z` in the
[KilnCMS repository](https://github.com/The-Verscienta/kiln_cms).

## Unreleased

### Changed

- **`Kiln.FieldType`'s docs cover fields inside rows.** From the KilnCMS release
  after 1.19 a plugin type can be a sub-field of a repeating group or a flexible
  field. A client hook's `data-field` is then the address of its cell; a hook
  that sends `dataset.field` back unchanged, as the example does, needs no
  change. Documentation only: no callback or return shape changed.

## 1.9.0

### Changed

- **`c:Kiln.BackupDestination.list/1` may answer `bytes: nil` for a file
  whose size the store doesn't tell (kiln_cms#3838).** Never answer 0 for
  that: a file of 0 bytes counts as empty, and KilnCMS then reports the
  backup as incomplete when it rescans the destination. Additive: an adapter
  that always tells the size needs no change, and earlier KilnCMS releases
  accept `nil` too.
- **`Kiln.Tokens` logs a resolver that raises or exits by its kind, not its
  message.** A message can quote a request the resolver made. The return value
  is the same as before.
- **The docs of `Kiln.ImageBackend` and `Kiln.BackupDestination` say what
  KilnCMS shows and logs of an error.** Answer with an atom or a tagged tuple.
  From KilnCMS 1.19 only an error's kind is kept, except for a backup
  destination's sentence for the admin and what `check/0` answers.

## 1.8.1

### Changed

- **`c:Kiln.ImageBackend.fetch/1`'s doc says what each error means to
  KilnCMS (part of kiln_cms#3295).** Documentation only: no callback or
  return shape changed. From KilnCMS 1.18.1, `{:error, :not_found}` ends the
  work for that image, `{:error, {:rate_limited, retry_after_ms}}` waits that
  long without using up an attempt, and any other error is retried, then
  asked for again later. Answer `:not_found` only when the image is
  definitely gone.

## 1.8.0

### Added

- **`c:Kiln.BackupDestination.location/1`, optional: where a plugin's backup
  destination writes (kiln_cms#3118).** It answers `{:ok, {namespace,
  segments}}`, a string naming the store and the path inside it as a list
  of folders, or `:unknown`. With it, KilnCMS refuses a new destination of
  the adapter's kind that is, contains or sits inside another one of that
  kind, refuses an edit that would move a destination (a destination saved
  before is held to where it writes from its first edit), and stops
  retention on the destination while another destination of the kind
  overlaps it, or a destination of another plugin's kind (or one of this
  kind that can't tell) is stored. **That can turn off pruning that runs
  today**: without `location/1` a plugin's destination is pruned whenever
  `BACKUP_RCLONE_REMOTE` is unset. It is called with the settings only
  (`config.secrets` is empty) and must be pure. An adapter without it, or
  one that answers `:unknown` or raises, works as before. An adapter that
  already has a public `location/1` of its own should rename it: it is now
  taken for this callback (Elixir warns that `@impl` is missing), and
  KilnCMS calls it, reading any answer of another shape as `:unknown`. A plugin
  implementing it should require `{:kiln_plugin, "~> 1.8"}`; on an older
  KilnCMS the callback is never called.

### Changed

- **`c:Kiln.BackupDestination.kind/0`'s doc lists `webdav` among Kiln's own
  kinds, from KilnCMS 1.16 (part of kiln_cms#2222).** Documentation only: no
  callback or return shape changed. On KilnCMS 1.16 a plugin adapter of kind
  `webdav` is displaced by the core's, and `mix kiln.plugins.doctor` reports
  it; the destinations it saved are read by Kiln's adapter from then on.
- **`c:Kiln.Block.Renderer.render/2`'s doc says what KilnCMS adds to a
  block's `:web` HTML (kiln_cms#2466).** Documentation only: no callback or
  return shape changed. From KilnCMS 1.16 every `<pre>` in a plugin block's
  `:web` render is made keyboard-focusable and named
  (`tabindex="0" role="group" aria-label`, in the content's language), so a
  plugin needs to do nothing for a scrolling code block to pass axe's
  `scrollable-region-focusable`. A `<pre>` that already has a `tabindex` is
  left as the plugin wrote it.
- **`Kiln.Forms.SpamCheck.Context` documents the core's facts,
  `:fill_time_ms` and `:challenge`, with their possible values (part of
  kiln_cms#2503).** Documentation only: no callback or return shape changed.

## 1.7.0

### Added

- **`undescribed_images` on `Kiln.Advisory.Body`.** One
  `%{index: index, media_id: media_id}` per image with blank alt text, entry
  for entry with `images_missing_alt`. A check can leave out the decorative
  ones by comparing `media_id` with the `:decorative_media_ids` context fact
  the content editor now passes, a `MapSet`. When the fact is absent, treat no
  image as decorative. A plugin using the field should require
  `{:kiln_plugin, "~> 1.7"}`.
- **`Kiln.Advisory.Body` gains `video_count` and `videos_missing_captions`.**
  The number of video blocks with a source to play, and the top-level block
  index of each one with no captions track, one entry per video. Both have
  defaults, so existing checks and hand-built `%Body{}` structs are
  unaffected. A plugin reading them should require `{:kiln_plugin, "~> 1.7"}`.

- **`Kiln.Advisory.Body` has an `outline` field.** It holds the headings plus
  the block titles the page renders as `<h2>`, in document order, in the same
  shape as `headings`. It defaults to `[]`, and `headings` is unchanged. A
  check about heading levels should read `outline`, and its plugin should
  require `{:kiln_plugin, "~> 1.7"}`.

### Changed

- **`image_count` and `images_missing_alt` on `Kiln.Advisory.Body` now include
  each item of a gallery, and any other block with an `alt` field.** The core
  fills them, and used to count image blocks only. Their types are unchanged.
  `images_missing_alt` has one entry per image, so a gallery's index can
  repeat, as a columns block's already could.
- **`c:Kiln.FieldType.graphql_kind/1`'s doc says the kind also decides how a
  filter operand on the field compares (kiln_cms#2855).** Documentation only:
  no callback or return shape changed.

### Fixed

- **`c:Kiln.FieldType.widgets/1` documents the definition it is asked with
  (kiln_cms#2883).** The whole definition, every setting included, the same
  in the fields admin and on save; the admin used to pass only a few.

## 1.6.1

### Fixed

- **`Kiln.Advisory.Body.node_links/2` and `node_hrefs/1` no longer raise on a
  malformed Portable Text node (kiln_cms#2768).** A span whose `text` is a map
  or list, `children` that are not a list, or a link whose `href` is not a
  string now read as empty text instead of raising.

## 1.6.0

### Added

- **`c:Kiln.FieldType.multiple?/0` and `c:Kiln.FieldType.unique_items?/0`
  (kiln_cms#2680).** A field type that returns `true` from `multiple?/0` can
  hold a list of values, like a core scalar type: the fields admin offers "A
  list", `cast/2` runs once per item and must return one string or number,
  and the editor, API filters and schema export treat it as a list. The type
  must be a scalar (`input_parts/1` returns `[]`). `unique_items?/0` drops
  repeated items. Both are optional and not defaulted by `use
  Kiln.FieldType`; a type without them holds one value, as before. A plugin
  using them should require `{:kiln_plugin, "~> 1.6"}`.

## 1.5.0

### Added

- **`Kiln.BackupDestination` and `c:Kiln.Plugin.backup_destinations/0`
  (kiln_cms#2220).** A plugin can add a place in-app backups copy their files
  to, beside the built-in Local and Rclone destinations: `kind/0`, `label/0`,
  `fields/0` (the form a platform admin fills in), `validate/1`, `test/1`,
  `put/3`, `list/1`, `get/3`, `delete/2` and `describe/1`, each handed a
  `Kiln.BackupDestination.Config` whose `Inspect` hides its settings and
  secrets. The optional `supports/0` says whether `:list` and `:delete` work,
  which retention needs; `use Kiln.BackupDestination` defaults it to `[]`. An
  adapter must run in the calling process or in processes linked to it, and
  keep secrets out of a spawned process's arguments and state.
  `c:Kiln.Plugin.backup_destinations/0` defaults to `[]`; a plugin that does
  not override it is unchanged. A plugin using it should require
  `{:kiln_plugin, "~> 1.5"}`.

- **`c:Kiln.BackupDestination.put/3` gets `opts[:deadline]`, and may answer
  `{:ok, :already_present}` or `{:error, {:permanent, message}}`
  (kiln_cms#2223).** `opts[:deadline]` is the
  `System.monotonic_time(:millisecond)` instant the call must end by, passed
  on every call; ignore any other option you don't know. `{:ok,
  :already_present}` means the destination already holds the file with the
  same size and SHA-256, and Kiln records it as sent; answer it only when
  the store vouches for the content, not for a name. `{:error, {:permanent,
  message}}` is a failure no retry fixes, and fails the destination at once
  instead of on the backup's last attempt. Any other `{:ok, _}` from `put/3`
  is that file's error.

- **Resumable uploads: `Kiln.BackupDestination.Resume`, the `:resume`
  capability and the optional `c:Kiln.BackupDestination.abort_upload/3`
  (kiln_cms#2223).** An adapter that declares `:resume` in `supports/0` and
  implements `abort_upload/3` gets a `Kiln.BackupDestination.Resume` in
  `put/3`'s `opts[:resume]`:
  - `checkpoint`: what it last saved for this file, with string keys (a
    JSON round trip), or `nil`. At most 8 KiB as JSON, and never a secret.
    An optional `bytes_done` key, a non-negative integer, reports progress;
  - `attempt`: how many attempts have worked on this upload, from 1;
  - `save`: call it right after creating the store upload, before sending
    data, and after each part the store acknowledged. When it answers
    `{:error, :superseded}`, stop, abort a store upload created in this same
    call, and return `{:error, :superseded}`.

  The struct's `Inspect` shows only `attempt`. `abort_upload/3` frees an
  upload Kiln recorded; one the store no longer knows is `:ok`. An adapter
  that declares `:resume` without it is not resumed, and
  `mix kiln.plugins.doctor` reports it. The new types are
  `t:Kiln.BackupDestination.capability/0` and
  `t:Kiln.BackupDestination.upload/0`.

- **`c:Kiln.Plugin.staging_scrub/0` and `t:Kiln.Plugin.staging_scrub_entry/0`
  (kiln_cms#2975).** A plugin declares what the staging scrub does to each
  table its domains own: `{:purge, Resource}`, `{:rewrite, Resource, set:
  [attribute: value]}` or `{:keep, Resource, reason}`. Plain data, checked in
  full before the scrub changes anything. Defaults to `[]`. The core now
  refuses to scrub while a plugin or overlay owns a table no entry names,
  other than a content-type table, its history or a graduated join with no
  personal-looking column, so an overlay with such a table must declare it
  (and require `{:kiln_plugin, "~> 1.5"}`). A dependency plugin owns no
  tables and is unchanged.

## 1.4.0

### Added

- **`c:Kiln.Plugin.plug_routes/0` (kiln_cms#2272).** Controller-style routes
  (`{:post, "/hooks/ping", MyController, :create}`) and `forward`s to a Plug
  (`{:forward, "/feeds", MyRouter, []}`), mounted before the content-delivery
  catch-alls in a scope with no session or CSRF check. Defaults to `[]`; a
  plugin that does not override it is unchanged. A plugin using it should
  require `{:kiln_plugin, "~> 1.4"}`.

- **`c:Kiln.FieldType.graphql_kind/1`, an optional callback naming how the
  GraphQL API types a field's value (kiln_cms#2290).** Return `:string`,
  `:int`, `:float`, `:boolean`, `:date`, `:datetime` or `:json` for the value
  `cast/2` stores. The core serves it through the matching typed reader
  (`customInt(name:)`, …) and `fields(names:)`. It has no default and is not
  required: a type without it, or compiled against an older `kiln_plugin`, is
  served as `:json`, and so is any other return. A plugin that implements it
  should require `{:kiln_plugin, "~> 1.4"}`; publish this version to Hex before
  a plugin does. Additive: no callback or return shape changed.

- **`c:Kiln.FieldType.widgets/1` and `Kiln.FieldType.widget/2`, a choice of
  editor input per field (kiln_cms#2284).** A type lists the inputs an admin
  may pick between, default first (`[:number, {:stars, "Stars"}]`); the pick
  is stored on the field definition as a string, and `widget/2` reads it back
  inside `input_attrs/1`, `input_parts/1` or `input_hook/1`. Storage and
  delivery do not change. It has no default and is not required: a type
  without it offers no choice. A plugin that implements it should require
  `{:kiln_plugin, "~> 1.4"}`. Additive: no callback or return shape changed.

- **`Kiln.Security.Check` and `c:Kiln.Plugin.security_checks/0`
  (kiln_cms#2252).** A plugin can add a line to the console's Security
  posture page: `id/0`, `title/0`, `scope/0` (`:site` or `:deployment`) and
  `run/1`, which gets a `Kiln.Security.Check.Context` (site, build
  environment, clock, reader's locale; no actor) and answers a
  `Kiln.Security.Check.Result` built with `pass/2`, `warn/2`, `fail/2`,
  `unknown/2` or `n_a/2`. The core runs each check in its own process under a
  deadline (`timeout/0`, default 1000 ms); one that crashes, overruns or
  answers anything else shows as "could not run", never as a pass. Ids
  starting `core.` are reserved. `Kiln.Security.Check.conformance/1` checks a
  module without running it. `c:Kiln.Plugin.security_checks/0` defaults to
  `[]`. A plugin using it should require `{:kiln_plugin, "~> 1.4"}`.

- **A security check's `facts` and `summary` are published to monitoring,
  and `Kiln.Security.Check.Result` repairs invalid UTF-8 (kiln_cms#2521).**
  The core now serves the posture report as JSON at
  `GET /api/security/posture`, to the site's administrators (`:site` checks)
  or platform administrators (`:deployment` checks) who hold an API key.
  Each check's `id`, `title`, `summary`, `fix_path`, `docs_url` and `facts`
  are in it; `details` and `description` are not. So `facts` must never
  carry a secret, a token or a person's address: put names in `details`.
  - `Kiln.Security.Check.Result.sanitize/1` replaces each invalid UTF-8
    sequence with U+FFFD in the summary, every detail, every fact key and
    every string fact value, before it trims them, so a result always
    encodes as JSON.
  - `Kiln.Security.Check.Result.fix_path/1` and
    `Kiln.Security.Check.Result.docs_url/1` return `nil` for a value that is
    not valid UTF-8: a link is dropped, not repaired.
  - `Kiln.Security.Check.describe/1` is unchanged and still accepts a
    non-UTF-8 title or description; the core replaces the bad bytes when it
    lists the check, and lists a plugin whose `name/0` is not valid UTF-8
    under its module name.

- **`Kiln.Challenge.Provider` and `c:Kiln.Plugin.challenge_providers/0`
  (kiln_cms#2249).** A plugin can ship a human-verification provider that
  the operator picks with `CHALLENGE_PROVIDER`, beside the built-in
  Turnstile and reCAPTCHA v2. `c:Kiln.Plugin.challenge_providers/0` defaults
  to `[]`. `Kiln.Challenge.Provider.conformance/1` checks a provider the way
  the core does before using it: an unregistered or non-conforming provider
  leaves verification off rather than failing open. The core enforces the
  hostname and action a provider reports. A plugin using it should require
  `{:kiln_plugin, "~> 1.4"}`.

## 1.3.1

### Changed

- **`Kiln.Block.JsonSchema`'s `portable_text_block` definition declares the
  standard Portable Text keys (kiln_cms#2126).** `style`, `listItem`, `level`,
  `children` (spans with `text` and `marks`) and `markDefs` (with `href`),
  all optional, the definition still open, so a model generated from the
  schema keeps a block's text. Additive: a value that validated before still
  validates, and no callback or DSL option changed.

## 1.3.0

### Added

- **`Kiln.SafeFetch` (kiln_cms#2047).** A plugin that fetches a URL chosen
  by content or configuration — a feed poller, a link unfurler — can do it
  through the SDK: `get/2`, `head/2`, `post/3` and `request/3`, with the
  core's `KilnCMS.SafeFetch` doing the fetch inside a KilnCMS build. The
  address is checked and pinned against DNS rebinding, redirects are only
  followed on request and re-checked per hop, and the body is capped.
  Options outside the documented set are dropped. With no core loaded every
  call is an error unless `config :kiln_plugin, :safe_fetch` names a
  stand-in for the plugin's own tests. A plugin that uses it should require
  `{:kiln_plugin, "~> 1.3"}` and a KilnCMS core that implements it (the
  first release after 1.5.1).

## 1.2.0

### Added

- **`c:Kiln.ImageBackend.check/0` (kiln_cms#1955).** A backend can say whether
  its service answers with the settings it has, and what it found there, for
  System → Image backend. Optional: `use Kiln.ImageBackend` defaults it to
  `:unsupported`. A backend that implements it should require
  `{:kiln_plugin, "~> 1.2"}`.

## 1.1.0

### Added

- **Advisory checks (kiln_cms#1909).** `Kiln.Advisory` moved out of the
  KilnCMS core into this package with its `Finding`, `Context` and `Body`
  structs, under the same names, so a plugin that ships a check matching
  `%Kiln.Advisory.Context{}` can be a dependency. Such a plugin should
  require `{:kiln_plugin, "~> 1.1"}`. One part of `Kiln.Advisory.Body` did
  not come along: the block walk (`compute`, `from_typed`, `from_indexed`)
  matches the core's block types, so it stays in the core as
  `Kiln.Advisory.Walk`. `Body` keeps the three as deprecated delegates,
  which work only inside a KilnCMS build. A check never called them; it
  only reads the body the core hands it.

## 1.0.0

### Added

- **First release (kiln_cms#1909).** The compile-time plugin contract moved
  out of the KilnCMS core into this package, under the same module names:
  `Kiln.Plugin`, `Kiln.Block` and `Kiln.Block.*`, `Kiln.FieldType`,
  `Kiln.Tokens`, `Kiln.Forms.SpamCheck` (with its `Context`) and
  `Kiln.ImageBackend`. Nothing about them changed; what changed is that a
  plugin can now depend on them without depending on the core, so it can
  ship as a Hex, git or `path:` dependency. The first KilnCMS release after
  1.3.0 is the first core that builds against it.
