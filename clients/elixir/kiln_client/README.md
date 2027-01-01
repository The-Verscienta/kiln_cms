# KilnClient

[![Hex.pm](https://img.shields.io/hexpm/v/kiln_client.svg)](https://hex.pm/packages/kiln_client)
[![HexDocs](https://img.shields.io/badge/hex-docs-blue.svg)](https://hexdocs.pm/kiln_client)

Official Elixir client for the [KilnCMS](https://github.com/The-Verscienta/kiln_cms)
APIs:

- the JSON:API read surface (`/api/json/*`), published-only by default
- the JSON:API **write** surface: create, update, workflow transitions, soft-delete
- per-type keyword / semantic search and autocomplete, and hybrid search (`/api/search`)
- fired artifacts (`/api/content/:type/:slug`) and the `/api/sync` delta feed
- media uploads (multipart, URL import, direct-to-storage) and metadata edits
- editorial reads: revision history, restore, content releases
- image-transform URLs (`KilnClient.Image`) and webhook signature checks (`KilnClient.Webhook`)
- a minimal GraphQL helper for `/gql`

Extracted from the client Verscienta's production site built and hardened
against a live Kiln ([kiln_cms#300](https://github.com/The-Verscienta/kiln_cms/issues/300)).
Its job is to encode the safe defaults once, so consumers don't rediscover the
traps ([kiln_cms#297](https://github.com/The-Verscienta/kiln_cms/issues/297))
one production incident at a time.

## Installation

```elixir
def deps do
  [
    {:kiln_client, "~> 0.8"}
  ]
end
```

Requires Elixir 1.15+. The only runtime dependency is [Req](https://hex.pm/packages/req),
0.6.1 or later (earlier versions have published security advisories).
Before 1.0, a minor version may change behaviour; the [changelog](https://github.com/The-Verscienta/kiln_cms/blob/main/clients/elixir/kiln_client/CHANGELOG.md)
says when.

## Configuration

```elixir
config :kiln_client,
  base_url: "https://cms.example.com",
  api_key: System.get_env("KILN_API_KEY"),   # optional bearer key
  public_url: "https://cms.example.com",     # optional, defaults to base_url
  req_options: []                            # merged into every Req request
```

Mint delivery keys on a **`:viewer` account** (see Kiln's `docs/api.md` →
"API keys") so a leaked credential can't widen visibility anywhere.

Every function that makes a request also takes a per-call `:req` option: `Req` options merged into that
one request last, after the defaults and `req_options`. Use it to put a time
limit on a call that must not hang:

```elixir
KilnClient.semantic_search("posts", q, req: [receive_timeout: 1_500])
```

When the embedding backend is degraded, the semantic routes stall instead of
failing: one production instance took about 70 s per call and still answered 200.
If you have a keyword fallback, set a timeout on `semantic_search/3` and
`search/2` well above their healthy latency. The call is not retried, so a
timeout costs one request and doesn't add load to a backend that is already
struggling.

### Retries

The client makes only its own retries, and every other request goes out once:

| Call | Retries | Requests on a persistent 503 |
|---|---|---|
| `artifact/3` | a cold-cache 503, once after `:retry_delay_ms` (default 2000); `retry: false` turns it off | 2 (1 with `retry: false`) |
| `sync/1`, `sync_page/2` | a 503 page while an artifact compiles, `:retries` times (default 3 for `sync/1`, 0 for `sync_page/2`) | `:retries` + 1 per page |
| everything else | none | 1 |

Req's own retry step is off (`retry: false`), so a `408`, `429`, `5xx` or a
transport error (`:closed`, `:econnrefused`, `:timeout`) comes back as the
error on the first attempt. That includes `:closed` from a pooled keep-alive
connection the server had already dropped. To have Req retry reads, opt back
in per call or for every request:

```elixir
KilnClient.list("posts", req: [retry: :safe_transient, max_retries: 2, retry_delay: 500])

config :kiln_client, req_options: [retry: :safe_transient]
```

`:safe_transient` retries only `GET` and `HEAD`. Avoid `:transient` in
`req_options`: it retries writes too, and a retried `create/3` or transition
can run twice. Req's retries stack under the client's own, so with retries on,
one `artifact/3` call can cost several requests per attempt.

## Published-only by default

Kiln's read policy authorizes any `:editor`/`:admin` identity for **every**
workflow state — including a service API key minted on such an account. This
client therefore reads the **server-side filtered surfaces** by default:

| Call | Route |
|---|---|
| `list/2`, `one/3`, `by_ids/3` | `GET /api/json/:plural/published` |
| `text_search/3` | `GET /api/json/:plural/search/published` |
| `semantic_search/3` | `GET /api/json/:plural/semantic-search/published` |
| `autocomplete/3` | `GET /api/json/:plural/autocomplete/published` |

The `state == :published` filter lives in the server action, so it holds
whatever identity your key carries. Editor-facing callers that genuinely need
drafts opt out **per call** with `published: false` (which uses the plain
routes and requires an editor/admin bearer key).

The hybrid `search/2` (`GET /api/search`) has no published-only variant —
its visibility follows the credential, which is why viewer-minted keys matter.

## Usage

```elixir
# Lists, filters, includes, pagination
{:ok, %{items: posts, total: total}} =
  KilnClient.list("posts", filter: %{locale: "en"}, include: ["tags"], limit: 10)

# First match, or {:error, %KilnClient.Error{reason: :not_found}}
{:ok, post} = KilnClient.one("posts", %{slug: "hello-world", locale: "en"})

# By id, in the order given; misses are dropped (chunked at the server's 100-row cap)
{:ok, featured} = KilnClient.by_ids("posts", featured_ids)

# Admin-defined custom fields (filter[…] can't reach into custom_fields)
{:ok, %{items: cheap}} =
  KilnClient.list("entries",
    filter: %{type_name: "product"},
    custom_filter: %{price: {:lte, 10}}
  )

# Sort search results by a custom field (explicit :sort wins, then :custom_sort, then relevance)
{:ok, %{items: hits}} = KilnClient.text_search("entries", "tea", custom_sort: ["price"])

# The dynamic-type registry (editor-or-above key) and its custom-field schema
{:ok, product_type} =
  KilnClient.one("type-definitions", %{name: "product"}, include: ["field_definitions"])

# Search
{:ok, %{items: hits}} = KilnClient.text_search("posts", "elixir", locale: "en")
{:ok, %{items: near}} = KilnClient.semantic_search("posts", "functional programming")
{:ok, %{items: sugg}} = KilnClient.autocomplete("posts", "eli")
{:ok, sections} = KilnClient.search("kiln", facets: true)

# Rendered content (fired artifact; retries once on a cold cache)
{:ok, artifact} = KilnClient.artifact("posts", "hello-world", surface: "json")

# When it was last written (ISO 8601); nil before Kiln 1.18 and with :as_of
artifact["updated_at"]

# The same document as it was on a date, and the collection as it was then
{:ok, then} = KilnClient.artifact("posts", "hello-world", as_of: ~D[2026-01-01])
{:ok, %{"entries" => entries}} = KilnClient.content_as_of("post", ~D[2026-01-01])

# Mirror the public site: a snapshot the first time, then upserts AND
# deletes since the stored cursor (anonymous view, whatever key is set)
{:ok, %{items: items, cursor: cursor}} = KilnClient.sync(cursor: stored_cursor)

# ...or one page at a time, to stream it
{:ok, %{"items" => page, "cursor" => next, "has_more" => more?}} =
  KilnClient.sync_page(stored_cursor)

# The live delivery schema, for generating typed models
{:ok, json_schema} = KilnClient.schema(types: ["post"])

# ...or the same schemas as OpenAPI 3.1 components, for an OpenAPI generator
{:ok, %{"components" => %{"schemas" => schemas}}} =
  KilnClient.schema(format: :openapi, types: ["post"])

# Join relationships through the included lookup
{:ok, %{items: [post | _], included: included}} =
  KilnClient.list("posts", include: ["tags"], limit: 1)

tags = KilnClient.resolve(post, "tags", included)
```

Results are flattened JSON:API resources: the `attributes` map (string keys)
plus `"id"`/`"type"`, with relationships reduced to `{type, id}` ref maps.

To let Kiln check that your page shows the latest change, put the artifact's
own `id` and `updated_at` in the page's `<head>`, and leave the tag out when
`updated_at` is missing:

```heex
<meta
  :if={@page["updated_at"]}
  name="kiln-revision"
  content={"#{@page["id"]}@#{@page["updated_at"]}"}
/>
```

A Kiln admin then approves the page's address
([Check that the page really changed](https://github.com/The-Verscienta/kiln_cms/blob/main/docs/webhooks.md#check-that-the-page-really-changed)).

## Routing, navigation and forms

A headless front end's catch-all route asks what lives at the URL, then
renders it or redirects. Every answer is `{:ok, verdict}`, including
`"not_found"`, which the server sends as a 404:

```elixir
case KilnClient.resolve_path(conn.request_path, locale: locale) do
  {:ok, %{"status" => "ok", "type" => type, "slug" => slug, "locale" => found_in}} ->
    {:ok, page} = KilnClient.artifact(type, slug, locale: found_in)
    {:ok, nav} = KilnClient.menu("main", locale: found_in)
    render(conn, :page, page: page, nav: nav)

  {:ok, %{"status" => "moved", "to" => to}} ->
    conn |> put_status(301) |> redirect(to: to)

  {:ok, %{"status" => "not_found"}} ->
    send_resp(conn, 404, "Not found")
end

{:ok, %{"menus" => menus}} = KilnClient.menus()
{:ok, %{"default" => default, "fallbacks" => chains}} = KilnClient.locales()
{:ok, %{"site_name" => name, "twitter_site" => handle, "social_image_url" => image}} =
  KilnClient.site()
{:ok, %{"related" => related}} = KilnClient.related("post", "hello-world", limit: 3)
{:ok, %{"places" => places}} = KilnClient.open_now("page", "our-shops")
```

`menu/2`, `related/3`, `open_now/3` and `resolve_path/2` take `:locale`, plus
`fallback: false` to turn the site's fallback chain off and
`:fallback_locale` to name one fallback. The result's `"locale"` says which
translation answered.

`site/1` (`GET /api/site`) returns the site-wide values a page's link-preview
tags fall back to when a document has none of its own: `"twitter_site"`
(`"@handle"`) and `"social_image_url"` are `nil` when unset. It never sends
the API key, and needs a server with that route (kiln_cms#3167).

Forms render from their schema and submit as JSON:

```elixir
{:ok, %{"fields" => fields, "honeypot_field" => honeypot}} = KilnClient.form("contact")

case KilnClient.submit_form("contact", params) do
  {:ok, %{"message" => thanks}} -> thanks
  {:error, %KilnClient.Error{reason: :validation} = e} -> KilnClient.Error.field_errors(e)
end
```

`submit_form/3` is anonymous by design and never sends the configured key.
When it relays a visitor's browser submission, pass the honeypot field and
`"_kiln_rendered_at"` through untouched, so the server's spam checks see
them. A filled honeypot is discarded and still answers success, so never set
it yourself.

A successful result can include `"redirect_url"`: where the form's admin
wants visitors to go next (kiln_cms#2264). It's a path or a full address, and
it's there only if the server's check passes. **The client never follows it;
your app decides.** A path belongs to the site showing the form. It must start
with one `/`, and still be on your site's origin after it's resolved. Follow a
full address only if its origin is on your app's own list. See
[Where to send the visitor next](https://github.com/The-Verscienta/kiln_cms/blob/main/docs/api.md#where-to-send-the-visitor-next).

A form an admin splits with page breaks has more than one entry in the
schema's `"steps"` (kiln_cms#2266): `%{"title", "description", "fields" =>
[name]}`, in form order, where `"fields"` names that step's fields from the
schema's `"fields"` (which never lists a page break). A form with no page
break is one step, a closed form has none, and older servers send no
`"steps"` at all. Show one step at a time if you like, but call
`submit_form/3` once, at the end, with every step's answers. See
[Split a form into steps](https://github.com/The-Verscienta/kiln_cms/blob/main/docs/forms.md#split-a-form-into-steps).

A field of type `"file"` is a file upload, which the API doesn't take: its
`"supported"` is `false`, and a value sent under its name is refused. A form
that requires one can't be submitted through the API. Send the visitor to the
form's own page instead. See
[Take a file on a form](https://github.com/The-Verscienta/kiln_cms/blob/main/docs/forms.md#take-a-file-on-a-form).

A form whose schema has a `"challenge"` asks for a human-verification check
(Cloudflare Turnstile, Google reCAPTCHA v2 or a plugin's, set up by the
operator or by the site itself, so read the provider and site key from each
form), which the visitor's browser has to draw from the schema's
`"script_url"`, `"global"`, `"render_options"`, `"site_key"`,
`"action_option"` and `"onload_param"` (see
[Draw the widget in your own front end](https://github.com/The-Verscienta/kiln_cms/blob/main/docs/api.md#draw-the-widget-in-your-own-front-end)).
Relay its token untouched as `"_kiln_challenge"` (a reCAPTCHA widget posts
it as `"g-recaptcha-response"`, which the server also accepts); the result
then carries
`"challenge" => "verified"`, or `"held"` when the submission was stored for
review instead of being acted on. A refused token is `reason: :validation`
with `"_kiln_challenge"` in `KilnClient.Error.field_errors/1`. See
[Public forms](https://github.com/The-Verscienta/kiln_cms/blob/main/docs/human-verification.md#public-forms).

A front end's draft mode mints a preview link where the key lives and hands
only the token to the browser:

```elixir
{:ok, %{"token" => token, "url" => url}} =
  KilnClient.mint_preview("post", draft_id, api_key: editor_key)
```

## Image transforms

`KilnClient.Image` builds URLs for Kiln's on-the-fly image transforms
(`GET /media/:id/t/:ops`) from a media item as the client returns it. Pure
string building — no request is made.

```elixir
# `media` is a media item as the client returns it — e.g. joined through
# `resolve/3` — needing "id", "url", "focal_x"/"focal_y" (and "width"/"height"
# for a srcset); atom keys work too.
KilnClient.Image.url(media, width: 800, aspect_ratio: "16:9", format: :auto)
#=> "https://cms.example.com/media/<id>/t/w_828,ar_16:9,fm_auto,v_4b87b277"

KilnClient.Image.srcset(media, aspect_ratio: "16:9", format: :auto)
#=> "https://cms.example.com/media/<id>/t/w_256,ar_16:9,fm_auto,v_… 256w, …"
```

Options: `:width`, `:height`, `:aspect_ratio` (`"16:9"` or `{16, 9}`),
`:dpr` (1–3), `:fit` (`:cover`/`:contain`), `:crop` (`:focal`, `:center`,
`:top`, `:bottom`, `:left`, `:right`), `:format` (`:auto`, `:jpg`, `:png`,
`:webp`, `:avif`), `:quality` (1–100). `srcset/2` also takes `:widths`
and refuses `:width` (it raises `ArgumentError`).
`path/2` gives the root-relative path; `KilnClient.image_url/2` and
`KilnClient.image_srcset/2` are shorthands.

**Unsigned** (the default) URLs are served only for allowlisted values, so
`:width`/`:height` snap up to Kiln's size ladder (pass `:sizes` if the server's
ladder was changed). **Signed** URLs take any size exactly as given. Signing
needs the server's `KILN_IMAGE_TRANSFORM_KEY`, which is a server-side secret —
configure it only in code that runs on your server, never in a browser bundle:

```elixir
config :kiln_client, image_transform_key: System.get_env("KILN_IMAGE_TRANSFORM_KEY")
```

Pass `sign_key: nil` on a call to build an unsigned URL anyway.

## Verifying webhooks

`KilnClient.Webhook.verify/4` checks a delivery's `x-kilncms-webhook-signature`
(`t=<unix>,v1=<hex>`, an HMAC-SHA256 of `"<t>.<raw body>"`) against the
endpoint's signing secret. It refuses a `t` more than five minutes from your
clock, so a captured request can't be replayed later. Verify the **raw** body.
A re-encoded parse won't match.

```elixir
with [header] <- Plug.Conn.get_req_header(conn, KilnClient.Webhook.signature_header()),
     :ok <- KilnClient.Webhook.verify(secret, conn.assigns.raw_body, header) do
  %{"event" => event, "delivery_id" => delivery_id, "data" => data} =
    Jason.decode!(conn.assigns.raw_body)

  # delivery_id is stable across retries: remember it for the window to drop duplicates.
else
  _ -> send_resp(conn, 400, "bad signature")
end
```

The error reasons are `:malformed`, `:expired` and `:mismatch`. Pass
`tolerance: seconds` to change the window.

## Media uploads

Files enter the library over REST, not JSON:API — but they are **writes** like
any other: they take a `:read_write` API key per call (`api_key:`) or from
config, refuse with `{:error, %KilnClient.Error{reason: :no_api_key}}` before
sending anything when there is none, and report failures as the same error
struct (a read-only key is `reason: :forbidden`).

```elixir
# Multipart, streamed from disk; metadata optional.
{:ok, item} = KilnClient.upload_media("priv/kiln.jpg", alt: "The kiln at dusk", focal_x: 0.3)
item["processing"]  # true while a video's metadata strip is pending — its url isn't live yet

# Server-side fetch of a public URL (SSRF-guarded, ≤ 25 MB).
{:ok, item} = KilnClient.import_media("https://example.com/cat.png", tag_ids: [tag_id])

# Metadata edits: alt/caption/decorative/focal point/tags (add_tag_ids / remove_tag_ids merge).
{:ok, item} = KilnClient.update_media(item["id"], caption: "Firing day", add_tag_ids: [tag_id])

# Large files straight to object storage (server on S3 with a private bucket; else a 501).
{:ok, item} = KilnClient.upload_media_direct("footage.mp4", alt: "Loading the kiln")
```

`upload_media_direct/2` does three steps for you: presign, `PUT`, complete. To run
the `PUT` yourself (from a browser, say), call the two server legs on their own:
`begin_direct_upload/3` returns the presigned `"upload_url"`, `"headers"` and
`"token"`, and `complete_direct_upload/2` takes the token plus the same metadata
options.

The server byte-sniffs every file and runs it through the media library's own
pipeline — metadata stripping, size caps, variants. See Kiln's `docs/api.md` →
"Uploading media".

### Editorial reads (editor-or-above key)

For tools *about* the content — migrations, audit exports, launch dashboards —
never a delivery site's key. Anonymous calls are a 401, a viewer's key a 404.

Each of these calls takes the editor's key per call as `:api_key`, sent
instead of the configured one, so the configured key can stay a `:viewer`
delivery key. Without the option they send the configured key, and
`api_key: ""` sends none.

```elixir
editor = [api_key: System.fetch_env!("KILN_EDITOR_KEY")]   # editor, :read_write

# A document's version history, newest first (by id, not slug)
{:ok, %{"data" => revisions, "meta" => %{"next_cursor" => cursor}}} =
  KilnClient.list_revisions("post", post_id, [limit: 50] ++ editor)

# One revision's changes + the full document as it stood then
{:ok, %{"snapshot" => snapshot}} = KilnClient.revision("post", post_id, version_id, editor)

# Revert the content to it (a :read_write key; a read-only key gets a 403)
{:ok, %{"revision" => new_revision}} =
  KilnClient.restore_revision("post", post_id, version_id, editor)

# Content releases (read-only) and what each will publish or take down
{:ok, %{items: releases, included: included}} =
  KilnClient.list_releases([filter: %{state: "scheduled"}, include: ["items"]] ++ editor)

{:ok, release} = KilnClient.release(release_id, [include: ["items"]] ++ editor)

{:ok, %{items: items}} =
  KilnClient.list_release_items([filter: %{release_id: release_id}] ++ editor)
```

`list_revisions/3`, `revision/4` and `restore_revision/4` take the **singular**
type name and the document's id, not its slug.

`restore_revision/4` is a write: with no key passed or configured it returns
`{:error, %KilnClient.Error{reason: :no_api_key}}` without sending anything,
as `create/3` does. A restore can land without some values, for example one
whose field changed since: `"left_out"` in its result lists them (`"field"`,
`"reason"`, `"message"`).

## Writing content

`create/3`, `update/4`, `transition/4` (with `submit_for_review/3`,
`return_to_draft/3`, `publish/3`, `unpublish/3`) and `delete/3` drive Kiln's
JSON:API write surface (see
[`docs/json-api.md` → Writing](https://github.com/The-Verscienta/kiln_cms/blob/main/docs/json-api.md#writing-330)). They need
a **`:read_write` API key** — editor-or-above to create, update and submit for
review; admin to return to draft, publish, unpublish and delete. The key comes
from the per-call `:api_key` option, else the configured `:api_key`; with
neither, the call returns `{:error, %KilnClient.Error{reason: :no_api_key}}`
without sending anything.

A writer's key is the opposite of the `:viewer` key delivery reads want, so
keep the configured key for reads and pass the writer's per call:

```elixir
writer = [api_key: System.fetch_env!("KILN_WRITE_KEY")]   # editor, :read_write
admin = [api_key: System.fetch_env!("KILN_ADMIN_KEY")]    # admin, :read_write

# Always created as a draft, attributed to the key's owner.
{:ok, post} =
  KilnClient.create(
    "posts",
    %{title: "Written over the API", slug: "hello-api", body_markdown: "# Hello"},
    writer
  )

# Only what you send changes. `tag_ids` REPLACES the set; merge with
# add_tag_ids / remove_tag_ids instead (not both styles in one call).
{:ok, _} = KilnClient.update("posts", post["id"], %{add_tag_ids: [tag_id]}, writer)

{:ok, _} = KilnClient.submit_for_review("posts", post["id"], writer)
{:ok, _} = KilnClient.publish("posts", post["id"], admin)   # fires the artifacts
:ok = KilnClient.delete("posts", post["id"], admin)         # reversible soft-delete
```

- The first argument is the plural route, as for reads. The JSON:API `type`
  the server validates is derived from it (`"entries"` → `"entry"`); pass
  `type: "person"` for an irregular plural.
- A dynamic-type entry is created on `"entries"` with its
  `type_definition_id` — look it up with
  `KilnClient.one("type-definitions", %{name: "product"})`.
- Body content goes in `block_tree` (a list of block maps) or `body_markdown`,
  never both. When rewriting a `block_tree`, echo each block's `_id` (read them
  with `fields: %{"post" => ["block_ids"]}`) so the server can tell an edit
  from a replacement.
- Editing published content re-fires its artifacts; draft edits do not.
- `transition/4` takes any verb and kebab-cases it into the route, so a verb
  a newer server adds is reachable before a client release names it.

### Submitting drafts for review: a `:draft_write` key

A service that only sends content in for a person to review (user-submitted
articles, imported listings) should hold a **`:draft_write`** key instead of a
`:read_write` one (a Kiln server newer than 1.8, kiln_cms#2273). It may
`create/3`, and `update/4` a draft its account authored while it is still a
draft — nothing else: every transition (`submit_for_review/3` included),
`delete/3`, a live or someone else's document, tags, categories and all media
calls come back `reason: :forbidden`. Pass `on_behalf_of:` on the create to
record which of your users the draft is for:

```elixir
drafts = [api_key: System.fetch_env!("KILN_DRAFT_KEY")]   # viewer service account, :draft_write

{:ok, draft} =
  KilnClient.create("posts", %{title: "Reader tip", slug: "reader-tip"},
    drafts ++ [on_behalf_of: "user-42"])

draft["on_behalf_of"]          #=> "user-42"
draft["created_via_key_name"]  #=> the key's name
```

`on_behalf_of:` becomes the `X-Kiln-On-Behalf-Of` header. Kiln stores it on
the draft beside the key's id and name (`"created_via_key_id"`,
`"created_via_key_name"`) so a reviewer sees who it was for; it is never
authorization, and any other key's request ignores it. Those three attributes
are returned only to editors, admins and the key that created the draft;
everyone else's reads simply lack them, so treat them as optional. See Kiln's
[`docs/headless-consumer-guide.md`](https://github.com/The-Verscienta/kiln_cms/blob/main/docs/headless-consumer-guide.md#submitting-drafts-from-your-app-the-draft_write-key).

## GraphQL

```elixir
{:ok, %{"postBySlug" => post}} =
  KilnClient.graphql(
    "query ($slug: String!, $locale: String!) { postBySlug(slug: $slug, locale: $locale) { title } }",
    %{slug: "hello-world", locale: "en"}
  )
```

A minimal helper, not a GraphQL client: it posts `{query, variables,
operationName?}` to `/gql` (`operation_name:` option), sends the API key when
there is one (the published-content queries need none), and returns
`{:ok, data}` — or `{:error, %KilnClient.Error{reason: :graphql}}` with the
`errors` and any partial `data` when the response carries a top-level `errors`
list with at least one error map (entries that aren't maps are skipped, and
`:code` is the first map's). `{"data": null}` with no errors is `{:ok, %{}}`.
Any other 2xx body (`{}`, `null`, `[]`, `{"data": 1}`, `{"errors": []}`) is
not an answer to the query, and is
`{:error, %KilnClient.Error{reason: :unexpected_body}}`. No codegen. Ash **mutations** report a refused write inside `data` —
the payload's own `errors` field next to `result: nil` — so select
`errors { message code }` on mutations and check it.

## Errors

Every function returns `{:error, %KilnClient.Error{}}` on failure, reads and
writes alike. Branch on `:reason`:

| `:reason` | When |
|---|---|
| `:no_api_key` | a write (`restore_revision/4` included) with no key configured or passed — nothing was sent |
| `:unauthorized` / `:forbidden` | 401 (no/invalid/expired key) / 403 (the key's owner lacks the right) |
| `:not_found` | 404, or `one/3` matched nothing (reported as 404 too) |
| `:validation` | 400 / 422 — `KilnClient.Error.pointers/1`, `field_errors/1`. AshJsonApi answers most attribute errors with 400, not 422 |
| `:conflict` | 409 — a transition from the wrong state (`code: "invalid_state_transition"`, `KilnClient.Error.current_state/1`) or a lost race (`code: "conflict"`; a revision restore that loses one keeps `invalid_state_transition`) |
| `:rate_limited` | 429 — wait `:retry_after` seconds |
| `:server` | 5xx (a 503 may carry `:retry_after`) |
| `:transport` | no response (DNS, refused, TLS, timeout); the exception is in `:exception` |
| `:graphql` | `/gql` answered with top-level `errors` |
| `:storage_refused` | a direct upload's `PUT` to object storage answered non-2xx (e.g. a stale presigned URL); the store's raw body is in `:body` |
| `:unexpected_body` | a 2xx whose body isn't the expected shape: JSON of the wrong shape for the call, such as `null`, `{}` or a list where a document was promised, a JSON:API read whose `data` is missing or not resources, a `graphql/3` answer with neither a `data` map (or `null`) nor an error map in `errors`, or a media write with no `data` resource (the decoded body is in `:body`); a body that isn't JSON at all, such as a captive portal's or a CDN's HTML page (its first 1 KiB is in `:body`); or an empty body (`body: ""`), which no read sends and only `delete/3` accepts as success. A read carries the 2xx in `:status`. `{"data": []}` is not the wrong shape: it is an empty result |
| `:http` | any other status |

Every error also carries `:status`, `:code` (the first error's) and `:errors`
(the JSON:API `errors` list). The API key is only ever sent as the
`Authorization` header — no error carries it.

```elixir
case KilnClient.one("posts", %{slug: slug}) do
  {:ok, post} -> render(post)
  {:error, %KilnClient.Error{reason: :not_found}} -> not_found()
  {:error, %KilnClient.Error{reason: :rate_limited, retry_after: s}} -> retry_in(s)
  {:error, error} -> raise error
end
```

**Upgrading from 0.4:** reads used to return `{:error, {:http_status, status,
body}}`, a bare transport exception, or (from `one/3`) `{:error, :not_found}`.
Match on the struct instead: `{:http_status, 404, _}` becomes
`%KilnClient.Error{status: 404}`, `:not_found` becomes
`%KilnClient.Error{reason: :not_found}`, and an exception becomes
`%KilnClient.Error{reason: :transport, exception: e}`.
`KilnClient.Error.normalize/1` still accepts the old shapes.

## Testing your integration

Every request honors `req_options`, so [`Req.Test`](https://hexdocs.pm/req/Req.Test.html)
stubs the whole client without a running Kiln:

```elixir
# config/test.exs
config :kiln_client, req_options: [plug: {Req.Test, KilnClient}]

# in a test
Req.Test.stub(KilnClient, fn conn ->
  Req.Test.json(conn, %{"data" => [%{"id" => "1", "type" => "post", "attributes" => %{}}]})
end)
```

## Releasing

Publishing runs from `.github/workflows/release-clients.yml`, triggered only
by a tag named `kiln_client-vX.Y.Z` (it cannot match the core's `vX.Y.Z`
release tags). The workflow checks the tag equals `@version` in `mix.exs`,
runs the same format/compile/test gate as CI, builds the package with
`mix hex.build`, and — after approval in the `hex` environment — attests the
tarball's build provenance, proves a rebuild is byte-identical to it (Hex has
no "publish this tarball" task, but its tarballs are reproducible), and runs
`mix hex.publish --yes` (package and HexDocs).

1. Bump `@version` in `mix.exs`, add a `CHANGELOG.md` entry, and merge.
2. Tag the merge commit `kiln_client-vX.Y.Z` and push the tag.
3. Approve the run in the `hex` environment.

The package is owned on Hex by the maintainers' account (`the-verscienta`);
add co-owners with `mix hex.owner add kiln_client <user>`. The publish key is
the `HEX_API_KEY` secret on the repository's **`hex`** environment. That
environment needs a reviewer's approval for every run and only accepts
`kiln_client-v*` tags. To rotate the key, generate a new `api:write` key on
that account (hex.pm → Dashboard → Keys), replace the secret, then revoke the
old key.
