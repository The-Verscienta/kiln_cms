# Changelog — kiln_client

Versions follow [Semantic Versioning](https://semver.org/spec/v2.0.0.html);
before 1.0 a minor bump may change behaviour and says so here. Releases are
tagged `kiln_client-vX.Y.Z` in the
[KilnCMS repository](https://github.com/The-Verscienta/kiln_cms).

## Unreleased

### Changed (breaking)

- **`srcset/2` refuses a `:width` option (kiln_cms#3658).** A srcset sets
  each candidate's width, so a `:width` was silently replaced.
  `KilnClient.Image.srcset/2` and `KilnClient.image_srcset/2` now raise
  `ArgumentError` when the options have a `:width` key, whatever its value
  (`nil` counts) and even for an item without dimensions, where they used to
  return `nil`. This matches the JS client (kiln_cms#3606). To migrate: pass
  `:widths`, e.g. `srcset(item, widths: [800])`, or drop the option.

- **Req's own retries are off (kiln_cms#2730).** Req retries a `GET` or
  `HEAD` by default (`retry: :safe_transient`), so every read was retried
  underneath the client's own loops: one cold-cache 503 on `artifact/3` cost
  up to 8 requests over about 16 seconds, and still 4 with `retry: false`.
  The client now sets `retry: false` on every request, and its own retries
  are the only ones:

  | Call | Requests on a persistent 503 |
  |---|---|
  | `artifact/3` | 2 (1 with `retry: false`) |
  | `sync/1`, `sync_page/2` | `:retries` + 1 per page (default `:retries`: 3 for `sync/1`, 0 for `sync_page/2`) |
  | every other read | 1 |

  These answers from a read are no longer retried silently, and come back as
  the error on the first attempt: `408`, `429`, `500`, `502`, `503`, `504`,
  and the transport errors `:closed`, `:econnrefused` and `:timeout`. The
  `:closed` case includes a pooled keep-alive connection the server had
  already closed, which Req used to retry and which now
  returns `{:error, %KilnClient.Error{reason: :transport}}`. Writes are
  unchanged: Req never retried them.

  To have Req retry again, opt back in per call or for every request:

  ```elixir
  KilnClient.list("posts", req: [retry: :safe_transient, max_retries: 2, retry_delay: 500])

  config :kiln_client, req_options: [retry: :safe_transient]
  ```

  `:safe_transient` retries only `GET` and `HEAD`; `:transient` also retries
  writes, which is not safe for `create/3` or a transition. Passing
  `retry: false` in `:req`, as earlier README examples did, is now redundant.

- **`restore_revision/4` is a write (kiln_cms#2734).** It takes the key per
  call (`:api_key`) or from config, as `create/3` does. With neither it
  returns `{:error, %KilnClient.Error{reason: :no_api_key}}` and sends
  nothing; it used to send an anonymous `POST` and return `reason:
  :unauthorized` from the server's 401. It now asks for `application/json`,
  and its errors, a 404 included, are logged at warning level like every
  other write's.

- **An empty 2xx body is `:unexpected_body`, except on `delete/3`
  (kiln_cms#3129).** No route the client calls answers a 2xx with an empty
  body, `delete/3`'s soft-delete aside, but the client took one as an
  answer. A collection read (`list/2` and the like) returned an empty
  collection, `one/3` returned `reason: :not_found`, the plain-JSON reads
  and `artifact/3` with `surface: "llm"` returned `{:ok, ""}`, and `sync/1`
  and `release/2` crashed. Among the writes, `mint_preview/3` and
  `restore_revision/4` returned `{:ok, nil}`, `submit_form/3` returned
  `{:ok, ""}`, and `create/3`, `update/4`, the transitions and
  `update_media/3` returned `reason: :http, code: "empty_response"`. Every
  read, `artifact/3`'s `llm` surface included, and every write but
  `delete/3` now returns
  `{:error, %KilnClient.Error{reason: :unexpected_body, body: ""}}`, with
  `:status`, `:method` and `:path` set, and logs a warning that names the
  empty body. `delete/3` still returns `:ok` on an empty 204 or 200.

  The media upload functions (`upload_media/2`, `import_media/2`,
  `begin_direct_upload/3`, `complete_direct_upload/2`) already returned
  `:unexpected_body` on an empty body; that error now carries `body: ""` and
  the status instead of `body: nil` and no status.

  `sync/1` and `release/2` also return `:unexpected_body`, with the decoded
  body in `:body`, on a 2xx JSON answer of the wrong shape (`null`, `{}`),
  where they used to crash. Every other read that promises a shape now does
  the same (kiln_cms#3151, below).

- **A 2xx JSON body of the wrong shape is `:unexpected_body` on every read
  that promises a shape (kiln_cms#3151).** A body that is valid JSON but not
  what the route answers (`null`, `{}`, a top-level list) used to pass for an
  answer: a JSON:API read returned an empty collection, `revision/4` and
  `sync_page/2` returned `{:ok, nil}` or `{:ok, %{}}`, the plain-JSON reads
  returned whatever was decoded, and a `"data"` that wasn't resources
  (`"x"`, `[1]`) crashed the flattening. Each of these reads now returns
  `{:error, %KilnClient.Error{reason: :unexpected_body}}` with the 2xx in
  `:status`, the decoded body in `:body`, `:method` and `:path`, and logs a
  warning ending "with a JSON body of the wrong shape" (the body itself is
  never logged). What each read requires:

  | Read | A 2xx body must be |
  |---|---|
  | `list/2`, `one/3`, `by_ids/3`, `text_search/3`, `semantic_search/3`, `autocomplete/3`, `list_releases/1`, `list_release_items/1` | a JSON:API document: a map whose `"data"` is `nil`, a map or a list of maps, and whose `"included"`, when present, is a list of maps |
  | `release/2` | that, with `"data"` a map |
  | `sync/1`, `sync_page/2` | a map with an `"items"` list and a `"cursor"` key |
  | `revision/4`, `restore_revision/4` | a map whose `"data"` is a map |
  | `list_revisions/3` | a map whose `"data"` is a list |
  | `search/2` | a map whose `"results"` is a map |
  | `resolve_path/2` | a map with a `"status"` key |
  | `artifact/3` (except `surface: "llm"`), `content_as_of/3`, `schema/1`, `menus/1`, `menu/2`, `locales/1`, `related/3`, `form/2` | a map |

  A document with no resources, `{"data": []}`, is still a valid empty
  result, and `one/3` on it is still `reason: :not_found`. The errors
  `sync/1` and `release/2` already returned for `null` or `{}`
  (kiln_cms#3129) now carry `:status` too. Writes are unchanged: a `create/3`,
  `update/4` or transition answered `200 {}` is still `reason: :http, code:
  "empty_response"`, and `mint_preview/3` and `submit_form/3` check no shape.
  `graphql/3` checks its own (kiln_cms#3176, below).

  To migrate: a caller that matched `{:ok, nil}` from `revision/4` or
  `sync_page/2`, or treated an empty list from a `{}` answer as "no
  results", now gets the error instead; match `{:error,
  %KilnClient.Error{reason: :unexpected_body}}` and treat it as a broken
  answer, not an empty one.

- **A 2xx `graphql/3` answer that is not a GraphQL response is
  `:unexpected_body` (kiln_cms#3176).** `graphql/3` returned `{:ok, %{}}` for
  any 2xx JSON body without a top-level `"errors"` list, so `{}`, `null`,
  `[]`, `{"data": 1}` or `{"errors": []}` passed for an empty answer. A 2xx
  body must now be a map with either an `"errors"` list holding at least one
  map, or a `"data"` that is a map or `nil`. Anything else returns
  `{:error, %KilnClient.Error{reason: :unexpected_body}}` with the 2xx in
  `:status`, the decoded body in `:body`, `method: :post` and
  `path: "/gql"`, and logs a warning ending "with a JSON body of the wrong
  shape", as the other reads do (kiln_cms#3151).

  Unchanged: `{"data": null}` with no errors is still `{:ok, %{}}`, and an
  `"errors"` list with at least one map is still `reason: :graphql`, whatever
  `"data"` holds. The JavaScript client makes the same change.

  To migrate: code that read `{:ok, %{}}` as "nothing found" on one of these
  bodies now gets the error; match `{:error, %KilnClient.Error{reason:
  :unexpected_body}}` and treat it as a broken answer, not an empty one.

### Added

- **`KilnClient.open_now/3`** reads `GET /api/content/:type/:slug/open-now`:
  whether each place with opening hours in a published document is open at this
  moment, and when that changes. Needs a server with that route; an older one
  answers 404 (`:not_found`).

- **`restore_revision/4` documents `"left_out"` (kiln_cms#3995).** Restoring a
  revision can land without a value its field can't hold any more. The result
  lists each one with `"field"`, `"reason"` and `"message"`. An older KilnCMS
  refuses such a restore and doesn't send the key.

- **The docs describe a form schema's `"steps"` (kiln_cms#2266).** A form an
  admin splits with page breaks is answered in steps. `form/2` returns a
  top-level `"steps"` from newer servers: one
  `%{"title", "description", "fields" => [name]}` per step, in form order.
  The first step's `"title"` is `nil` when fields come before the first page
  break. A form with no page break is one step; a closed form has none.
  `"fields"` never lists a page break. Submit every answer once, at the end.
  No code change.

- **The docs describe a form field's `"limits"`.** They hold the limits of a
  `"date"`, `"time"` or `"datetime"` field, and the time zone its
  `"no_past"` uses. `nil` when the field has none. No code change.

- **The docs list the form field types `"time"` and `"datetime"`.** Their
  values are `"14:30"` and `"2026-12-01T14:30"`: no seconds and no time zone.
  The server refuses a value with a UTC offset. No code change.

- **`site/1` reads `GET /api/site` (kiln_cms#3168).** It returns the site's
  link-preview defaults, for the Open Graph and X card tags a front end
  renders when a document has none of its own:
  `{:ok, %{"site_name" => _, "twitter_site" => _, "social_image_url" => _}}`.
  The three keys are always present; `"twitter_site"` (`"@handle"`) and
  `"social_image_url"` (an absolute URL) are `nil` when unset, and any keys
  a newer server adds are kept. A 2xx missing one of the three is
  `:unexpected_body`. It never sends the API key, even a configured one: the
  answer is the same either way, and only an anonymous one can be shared by
  a cache. A 503 is `reason: :server` with any `Retry-After` in
  `:retry_after`, and is not retried. The route comes with kiln_cms#3167, so
  `site/1` needs a server that includes it.

- **Editorial reads take a per-call `:api_key` (kiln_cms#2734).**
  `list_revisions/3`, `revision/4`, `list_releases/1`, `release/2` and
  `list_release_items/1` send the `:api_key` passed to them instead of the
  configured one, so an application can keep a `:viewer` key in config for
  delivery and pass an editor's key only on these calls. The rule is the
  writes' rule: `api_key: ""` sends no key at all, and without the option the
  configured key is sent. The delivery reads (`list/2`, `one/3`, the searches
  and the rest) still take no `:api_key`.

- **`submit_form/3` documents `"redirect_url"` (part of kiln_cms#2264).** If
  a form has a redirect and it passes the server's checks, the result has it
  here: a path or a full address. Otherwise, or with an older server, the key
  is missing. **The client never follows it.** A path belongs to the site
  showing the form. Check a full address against your app's own list before
  you follow it. No code changed.

- **`form/2` documents each field's `"condition"`; `submit_form/3` documents
  the `"discarded"` key a newer server returns when it drops values sent for
  hidden fields (kiln_cms#2262).** A field's `"condition"` is `nil` (always
  shown) or `%{"action" => "show" | "hide", "rule" => rule}`; evaluate the
  fields in order, and a field its condition hides has no value for the
  rules after it. `submit_form/3` still returns `{:ok, _}` when the server
  drops a value sent for a hidden field; `"discarded"` lists those fields,
  and is absent when there are none or from an older server. Documentation
  only: no code change.

- **`form/2` and `submit_form/3` document the closed-form keys newer
  servers send (kiln_cms#2264).** The schema may carry `"accepting"`,
  `"closed_message"`, `"opens_at"` and `"closes_at"`. An inactive form with a
  closed message answers with `"accepting" => false` and `"fields" => []`
  instead of `:not_found`. A closed form's submission is a 422 whose body
  adds `"closed" => true`, `"reason"` and `"message"`. An address over the
  form's per-address limit gets an error on its email field. Documentation
  only: bodies are passed through as before.

- **`restore_revision/4` documents the `:conflict` error and
  `KilnClient.Error.current_state/1` (kiln_cms#2618).** A restore that loses a
  race returns `{:error, %KilnClient.Error{reason: :conflict}}`, and the server
  now sends the document's current state on this route, so
  `current_state/1` returns it. Documentation only: no code change.

### Fixed

- **A GraphQL `"errors"` list skips entries that aren't maps
  (kiln_cms#3176).** `graphql/3` took `:code` from the list's first entry and
  kept the whole list in `:errors`, so `{"errors": [null, {"code":
  "forbidden", …}]}` gave `code: nil`. It now keeps only the error maps, as
  the JavaScript client does: `:errors` holds the maps and `:code` comes
  from the first of them. A list with no map at all is no longer an error
  list: beside a `"data"` map (or `null`) the call returns `{:ok, data}`, and
  without one it is `:unexpected_body` (above). A 400 answer whose list
  holds no map (`{"errors": [[]]}`, `[null]`, `["x"]`) is not a GraphQL
  error either (kiln_cms#3649): it returns `{:error, %KilnClient.Error{reason:
  :validation, status: 400}}` with the decoded body in `:body` and `:errors`
  empty, where 0.8.0 returned `reason: :graphql` with the raw list. This
  matches the JS client, which throws `KilnValidationError` for it. Kiln's
  own server never sends such a list.

- **A 2xx answer that isn't JSON is an error (kiln_cms#2735).** A captive
  portal, a CDN error page or a proxy answering `200 text/html` in Kiln's
  place used to be read as Kiln's answer: `list/2` returned
  `{:ok, %{items: []}}`, `graphql/3` returned `{:ok, %{}}`, and `sync/1` and
  `release/2` crashed. Reads, writes and `graphql/3` now return
  `{:error, %KilnClient.Error{reason: :unexpected_body}}` with `:status`,
  `:method`, `:path`, and the first 1 KiB of the body in `:body` (cut on a
  UTF-8 character boundary), and log a warning. An empty 2xx is one too,
  except on `delete/3` (kiln_cms#3129, under Changed). `artifact/3` with
  `surface: "llm"` returns its Markdown as a binary, as before; its spec and
  doc now say so.

- **`by_ids/3` keeps the caller's `:filter`.** It replaced the filter with
  the id list, so `by_ids("entries", ids, filter: %{locale: "fr"})` returned
  entries in every locale. The id condition is now merged into the caller's
  filter, as the JavaScript client already did.

## 0.8.0

### Added

- **OpenAPI components (kiln_cms#2274):** `schema/1` takes `format:
  :openapi` (or `"openapi"`), which asks for `GET /api/schema?format=openapi`,
  the delivery schema as an OpenAPI 3.1 document; the result is a map either
  way. `:json` (or `"json"`) is the default and sends no `format`. Any other
  value raises `ArgumentError` before a request is made, since the text
  formats (`typescript`, `swift-graphql`, ...) are not maps. Needs a server
  with #2274; an older one answers `400` (`invalid_format`).

- **Human verification on forms (kiln_cms#2249):** `form/2` and
  `submit_form/3` document the new response keys. A form's schema may carry
  `"challenge"`, `nil` or the widget's `"provider"`, `"site_key"`,
  `"script_url"`, `"action"` and `"field"` (`"_kiln_challenge"`); relay the
  visitor's token in the params under that name. The submit result then
  carries `"challenge" => "verified"` or `"held"` (stored for review, not
  acted on); a refused token is `reason: :validation` with
  `"_kiln_challenge"` in its field errors. Documentation only: the client
  passes both through unchanged, and servers older than this send neither.

- **Any provider's widget (kiln_cms#2249):** the documented `"challenge"`
  keys now include `"global"`, `"onload_param"`, `"render_options"`,
  `"action_option"`, `"interactive"` and `"api"`, which describe how the
  visitor's browser draws the operator's provider (Cloudflare Turnstile,
  Google reCAPTCHA v2 or a plugin's). A server relaying a browser's
  reCAPTCHA submission may find the token under `"g-recaptcha-response"`;
  the server accepts it there too. Documentation only.

## 0.7.0

### Added

- `text_search/3` and `semantic_search/3` take `:custom_sort` (kiln_cms#2292).
  The server also accepts a custom field's bare name in `:filter` / `:sort`,
  but this client keeps emitting `custom_filter` / `custom_sort`, the stable form.

- **`:draft_write` keys (kiln_cms#2273):** `create/3` takes `on_behalf_of:`,
  sent as the `X-Kiln-On-Behalf-Of` header, which Kiln records on a draft
  created with a `:draft_write` API key so reviewers see which of your users
  it was for. Stored only, never authorization; `nil` sends nothing, and
  other writes never send it (the server reads it on `POST` only). The module
  doc and README describe what a `:draft_write` key may do, and the three
  optional provenance attributes (`"created_via_key_id"`,
  `"created_via_key_name"`, `"on_behalf_of"`) a created record carries back.
  Needs a Kiln server newer than 1.8; an older one ignores the header.

## 0.6.0

### Added

- **Parity with the JS client (kiln_cms#2127):** `artifact/3` takes `:as_of`
  for a point-in-time read (a `DateTime`, `NaiveDateTime`, `Date` or ISO 8601
  string). `content_as_of/3` reads a collection as it was then.
  `mint_preview/3` mints a draft preview token, needing a key like the writes.
  `schema/1` reads the live delivery schema. `sync_page/2` reads one page of
  `/api/sync` for callers that stream.
- **Headless routing, navigation and forms (kiln_cms#2128):**
  `resolve_path/2` (`GET /api/resolve`), `menus/1` and `menu/2`
  (`GET /api/menus[/:key]`), `locales/1`, `related/3`
  (`GET /api/content/:type/:slug/related`), and `form/2` / `submit_form/3`
  (`GET`/`POST /api/forms/:slug`). `resolve_path/2` returns the server's
  `"not_found"` verdict as `{:ok, %{"status" => "not_found"}}`, not an error.
  `submit_form/3` never sends the configured API key.
- `menu/2`, `related/3` and `resolve_path/2` take `:fallback` and
  `:fallback_locale` beside `:locale`.
- `KilnClient.Error.field_errors/1` also reads a refused form submission's
  `%{"errors" => %{field => message}}` body.

`resolve_path/2` is not named `resolve`, because `resolve/3` already joins a
relationship through an included lookup.

## 0.5.0

### Changed (breaking)

- **Reads return `%KilnClient.Error{}` too.** `list/2`, `one/3`, `by_ids/3`,
  the searches, `artifact/3`, `sync/1`, the revision and release reads, and
  `restore_revision/4` now fail with `{:error, %KilnClient.Error{}}`, the same
  struct the writes and `graphql/3` already returned, with the same `:reason`,
  `:status`, `:code`, `:errors`, `:retry_after`, `:method` and `:path`. This
  is the JS client's model (one `KilnError` hierarchy), and it means one
  error handler covers every call. Upgrading:

  | Before (0.4) | Now |
  |---|---|
  | `{:error, {:http_status, status, body}}` | `{:error, %KilnClient.Error{status: status, body: body}}` |
  | `{:error, %Req.TransportError{} = e}` (any exception) | `{:error, %KilnClient.Error{reason: :transport, exception: e}}` |
  | `one/3`: `{:error, :not_found}` | `{:error, %KilnClient.Error{reason: :not_found, status: 404}}` |

  `KilnClient.Error.normalize/1` still converts the old shapes, so code that
  already normalized keeps working unchanged. A 404 from a read is still not
  logged.

## 0.4.1

### Security

- **Requires Req 0.6.1 or later** (`>= 0.6.1 and < 1.0.0`, was `~> 0.5`).
  The old requirement let Mix resolve Req 0.5.x, which has two published
  advisories: EEF-CVE-2026-49755 (HIGH, a decompression bomb in auto-decoded
  response bodies) and EEF-CVE-2026-49756 (LOW, header injection in multipart
  uploads, the encoding `upload_media/2` uses). Both are fixed in Req 0.6.1.
  Nothing else changes. If your lock already has Req 0.6.1 or later, this
  release changes nothing for you. If it has 0.5.x, `mix deps.update req`
  moves it.

## 0.4.0

### Added

- **`KilnClient.Webhook` documents `data.affected`** (kiln_cms#1925): on a
  content event, Kiln 1.3.0 and later list the published documents whose
  fired artifacts embed the changed one, each
  `%{"type", "id", "slug", "locale"}`, so a cache can drop those pages in the
  same step as the document itself. The decoded payload is a plain map, so
  nothing in the client's API changes.

### Changed

- **Media writes return `%KilnClient.Error{reason: :unexpected_body}`** when
  Kiln answers 2xx without a `data` resource. `upload_media/2`,
  `import_media/2` and `complete_direct_upload/2` used to return a bare
  `{:error, {:unexpected_body, body}}` tuple, contradicting the documented
  `{:error, %KilnClient.Error{}}`; the body is now in `:body` and the endpoint
  in `:path`, matching `begin_direct_upload/3`. Code matching the old tuple
  needs updating.

### Fixed

- `KilnClient.Error`'s `reason` type, its moduledoc and the README's Errors
  table now list `:storage_refused` (a direct upload's `PUT` to object storage
  answered non-2xx) and `:unexpected_body`, which the client already returned.

## 0.3.0

### Added

- **Writes against the JSON:API write surface (kiln_cms#330):** `create/3`,
  `update/4`, `delete/3` (the reversible soft-delete), and `transition/4` with
  wrappers for the four verbs the server routes — `submit_for_review/3`,
  `return_to_draft/3`, `publish/3`, `unpublish/3`. Every write needs a
  `:read_write` API key, per call (`api_key:`) or configured, and returns
  `{:error, %KilnClient.Error{reason: :no_api_key}}` without sending anything
  when there is none.
- **`graphql/3`** — `POST /gql`, returns `{:ok, data}`; a top-level `errors`
  array is `{:error, %KilnClient.Error{reason: :graphql}}`.
- **Media uploads (kiln_cms#1576):** `upload_media/2` (multipart
  `POST /api/media`, streamed from disk), `import_media/2`,
  `update_media/3` for alt text, caption, the decorative flag, the focal point
  and tags, and `upload_media_direct/2` — which presigns, `PUT`s straight to
  object storage and completes; `begin_direct_upload/3` /
  `complete_direct_upload/2` are the two legs on their own. Uploads are
  writes: they take the key per call (`api_key:`) or from config, refuse with
  `reason: :no_api_key` before sending anything, and return the same
  `%KilnClient.Error{}` as every other write.
- **`KilnClient.Error`** — the error writes and `graphql/3` return, with a
  `:reason` atom per failure class (`:forbidden`, `:validation`, `:conflict`,
  `:rate_limited`, …), the JSON:API `errors` list, `:retry_after` from the
  `Retry-After` header, and `pointers/1` / `field_errors/1` /
  `current_state/1` helpers.
- `KilnClient.Error.normalize/1` converts a read function's error into the
  struct, for callers that want one error handler.

### Unchanged

- The read functions keep their return shapes exactly, including
  `{:error, {:http_status, status, body}}` — no read caller needs to change.

## 0.2.2

- `by_ids/3` chunks id lists at the server's 100-row page cap; past it,
  existing records were silently indistinguishable from misses
  (kiln_cms#1404).

## 0.2.1

- Per-type searches forward `:tag_ids` (kiln_cms#1219).

## 0.2.0

- Per-call `:req` overrides; `:sort` and `:limit` on the per-type searches
  (kiln_cms#511).

## 0.1.0

- First version: published-by-default JSON:API reads, per-type and hybrid
  search, fired artifacts (kiln_cms#317).
