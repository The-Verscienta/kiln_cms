# @kiln-cms/client

Official JS/TS client for the [KilnCMS](https://github.com/The-Verscienta/kiln_cms)
APIs — the JSON:API read surface at `/api/json/*`, the JSON:API **write**
surface (create, update, workflow transitions, soft-delete), per-type and
hybrid search, fired artifacts at `/api/content/:type/:slug` (including
`?as_of=` point-in-time reads), preview tokens, and a minimal GraphQL helper
for `/gql`. Ships with **`kiln-types`**, a
generator that turns a running site's `GET /api/schema` into TypeScript
declarations — admin-defined dynamic content types and custom fields included.

A port of the official Elixir client
([`clients/elixir/kiln_client`](../elixir/kiln_client/README.md)), which was
extracted from a production consumer and hardened against a live Kiln; it
encodes the safe defaults so consumers don't rediscover the traps one incident
at a time. See Kiln's
[headless consumer guide](../../docs/headless-consumer-guide.md) and
[JSON:API reference](../../docs/json-api.md) for the surfaces themselves.

Zero runtime dependencies; needs Node 18+ (native `fetch`) or any runtime with
the WHATWG fetch API. ESM only.

> **Publishing is prepared, not yet done.** The package metadata and the
> release workflow are in place (see [Releasing](#releasing)), but the first
> publish to npm is a manual maintainer step. Until it happens, consume the
> client from a checkout with
> `"@kiln-cms/client": "file:../path/to/clients/js"` (run `npm run build` in
> `clients/js` first) — that is exactly what
> [`examples/astro-blog`](../../examples/astro-blog) does.

## Try it against kilncms.dev

The project's own site, [kilncms.dev](https://kilncms.dev), answers anonymous
reads of its published content. Its guides are entries of a dynamic `doc`
type, so this runs as written, with no Kiln of your own:

```ts
import { createClient } from "@kiln-cms/client";

const kiln = createClient({ baseUrl: "https://kilncms.dev" });

const { items } = await kiln.list("entries", {
  filter: { type_name: "doc" },
  limit: 5,
});
const guide = await kiln.artifact("doc", "getting-started");
```

The quick start below uses `cms.example.com`, meaning a site of your own.

## Quick start

```ts
import { createClient } from "@kiln-cms/client";

const kiln = createClient({ baseUrl: "https://cms.example.com" });

// Filterable lists / metadata (slug, title, SEO, dates, relationships) —
// published-only by default, via the server-side /published feed.
const { items, included, total } = await kiln.list("posts", {
  filter: { tags: { slug: "news" } },
  sort: ["-published_at"],
  include: ["tags"],
  limit: 10,
});

// The rendered body of a published document: the fired artifact.
const doc = await kiln.artifact("post", "hello-world");
doc.blocks; // typed `_type`-discriminated blocks, ready to render
doc.updated_at; // when it was last written (ISO 8601); absent before Kiln 1.18 and with asOf

// What did this document say on March 1st, provably? (?as_of=)
const then = await kiln.artifact("post", "hello-world", { asOf: "2026-03-01" });

// Search (each also has semanticSearch / autocomplete twins).
const hits = await kiln.textSearch("posts", "firing schedules");

// Share-link previews: one draft, behind a signed 15-minute token. Mint on the
// server (an editor's `:read` key), redeem in the browser (no key needed).
const { token } = await kiln.mintPreview("post", draftId);
const draft = await kiln.preview(token);
```

To let Kiln check that your page shows the latest change, write the artifact's
own `id` and `updated_at` into the page's `<head>`, and leave the tag out when
`updated_at` is missing:

```ts
const revision =
  doc.updated_at && `<meta name="kiln-revision" content="${doc.id}@${doc.updated_at}">`;
```

A Kiln admin then approves the page's address
([Check that the page really changed](https://github.com/The-Verscienta/kiln_cms/blob/main/docs/webhooks.md#check-that-the-page-really-changed)).

Every list-shaped result is the flattened JSON:API document: each resource
becomes its `attributes` plus `id`/`type`, with relationships reduced to
`{type, id}` ref lists and side-loaded resources in an `included` lookup —
join them with `resolve(item, "tags", included)`.

### Try it live

[kilncms.dev](https://kilncms.dev) runs Kiln, and its guides are published
entries of a dynamic `doc` type, so you can point the client at it with no
key:

```ts
const kiln = createClient({ baseUrl: "https://kilncms.dev" });

const { items, total } = await kiln.list("entries", {
  filter: { type_name: "doc" },
  fields: { entry: ["slug", "title"] },
  limit: 5,
});
const doc = await kiln.artifact("doc", "getting-started");
const hits = await kiln.search("migrations");
const { publishedEntries } = await kiln.graphql(
  `{ publishedEntries(limit: 3) { count results { title slug } } }`,
);
```

`npx kiln-types --url https://kilncms.dev --type doc` generates its types.
Unset `KILN_API_KEY` first if your shell has one: the CLI sends it, and
kilncms.dev answers a key it did not issue with `401`. The site is read-only
for you and has few posts, so the `"post"` examples elsewhere in
this README need a site of your own.

## Generated types: `kiln-types`

The baseline types (`ArtifactDocument`, the `Block` union) describe every Kiln
site loosely. For _your_ site — your content types, dynamic types created in
the admin UI, custom fields — generate exact declarations from the live schema
instead of vendoring shapes that go stale the moment an admin adds a field:

```bash
npx kiln-types --url https://cms.example.com --out src/kiln-types.d.ts
```

```ts
import type { PostDocument } from "./kiln-types";
const post = await kiln.artifact<PostDocument>("post", "hello-world");
```

Options: `--url <base>` (default `$KILN_API_URL` or `http://localhost:4000`),
`--from <file>` (offline, from a saved `mix kiln.export.schema` document),
`--out <file>` (default stdout), `--check <file>` (compare, don't write; see
below), `--type post,page`, `--blocks-only`,
`--api-key <key>` (default `$KILN_API_KEY`). The CLI fetches through the
client's `schema()` method, so it shares the transport: 15s timeout, bearer
auth, `KilnHttpError` bodies.

### Fail CI when the types are stale

Commit the generated file, then check it in CI. `--check <file>` renders
exactly what `--out <file>` would write and compares it with the file,
writing nothing. Pass the same flags the file was written with, with
`--check` in place of `--out`:

```bash
npx kiln-types --url https://cms.example.com --type post,page --check src/kiln-types.d.ts
```

A match prints `… is up to date (…)` to stderr and exits `0`. A stale file
exits `1` with `… is out of date: line N is "…", the export has "…"` and the
`--out` to regenerate it. A missing file, an unreachable server and `--check`
together with `--out` exit `1` too. The wording matches
`mix kiln.export.schema --check`, so a repository that runs Kiln and one that
only talks to it read the same CI log.

The emitter is a faithful port of the server-side one
(`KilnCMS.SchemaExport.TypeScript`), so `kiln-types` and
`mix kiln.export.schema --format ts` produce the same declarations for the
same document — a promise both test suites enforce against the shared golden
in `test/fixtures/` (see `test/parity.test.ts` and the ExUnit twin
`test/kiln_cms/schema_export/type_script_parity_test.exs` in the Kiln repo),
so the two emitters cannot drift silently.

### OpenAPI components for another generator

If your toolchain already generates from OpenAPI, fetch the same schemas as an
OpenAPI 3.1 document instead. `schemaComponents()` takes the same `types` and
`blocksOnly` options as `schema()` and returns an `OpenApiComponentsDocument`:

```ts
import { writeFile } from "node:fs/promises";

const doc = await kiln.schemaComponents({ types: ["post"] });
doc.info.version; // "5": the fired-artifact format version, not the Kiln version
doc.components.schemas["block"]?.discriminator; // { propertyName: "_type", mapping: { heading: "#/components/schemas/block_heading", … } }
await writeFile("openapi/kiln.openapi.json", JSON.stringify(doc, null, 2));
```

Every `$defs` entry of `schema()` is a `components.schemas` entry of the same
name, the document union is `components.schemas.document` (absent with
`blocksOnly`), and both unions carry an explicit discriminator `mapping`.
There are no `paths`. The server's
[API guide](https://github.com/The-Verscienta/kiln_cms/blob/main/docs/api.md#the-same-schemas-as-openapi-components)
has the details.

## Published-only by default

Reads are published-only by default. Do not rely on the credential for that:
Kiln's read policy authorizes any `:editor` actor for every workflow state
(and admins bypass it outright), so an API key minted on a staff account would
otherwise see drafts through the plain index and the base search routes
(kiln_cms#297). This client reads the server-side filtered surfaces instead —
the `/published` feed and the `/search/published`,
`/semantic-search/published`, `/autocomplete/published` twins — whose
`state == :published` filter holds whatever identity the key carries. Callers
that genuinely need drafts must opt out per call with `published: false`.

Two related warnings from the consumer guide:

- **Mint delivery keys on a `:viewer` account.** The hybrid `search()` endpoint
  has no published-only variant — a bearer key widens it to whatever the
  minting account can see.
- **`?as_of=` is a history query, not a delivery** — point-in-time reads don't
  count as views in Kiln's analytics.

## Configuration

```ts
const kiln = createClient({
  baseUrl: "https://cms.example.com",
  apiKey: process.env.KILN_API_KEY, // optional bearer key
  timeoutMs: 15_000, // per-request default
  headers: { "x-custom": "1" }, // merged into every request
  fetch: myFetch, // the test seam
});
```

`fetch` is the test seam: pass a stub and the client is fully testable without
a running Kiln (see `test/helpers.ts`). Every call also accepts a per-request
`signal` — use it to bound a call that must not hang:

```ts
await kiln.semanticSearch("posts", q, { signal: AbortSignal.timeout(1_500) });
```

A degraded embedding backend _stalls_ the semantic routes without failing them
(measured at ~70s per call on a production instance that still answered 200 —
far too late to be useful). Callers with a keyword fallback should bound
`semanticSearch()` and `search()` well above their healthy latency.

`one()` resolves `null` when nothing matches (`{"data": []}`), and
`artifact()` retries a cold-cache 503 once before throwing; everything else
that fails throws — see [Errors](#errors). That includes a 2xx with an empty
body, which no read route sends: every call but a content or media write
throws `KilnUnexpectedBodyError` for one, `one()` included. So does a read
answered with JSON of the wrong shape, such as `null` or `{}` where a JSON:API
document was due, and a `graphql()` answer with neither a `data` object (or
`null`) nor a top-level `errors` array holding a plain object (not an array).

## API surface

| Method                               | Endpoint                                            | Notes                                                        |
| ------------------------------------ | --------------------------------------------------- | ------------------------------------------------------------ |
| `list(plural, opts)`                 | `GET /api/json/:plural[/published]`                 | filters, sorts, includes, sparse fieldsets, pagination       |
| `one(plural, filter, opts)`          | 〃                                                  | first match or `null`, `included` merged in                  |
| `byIds(plural, ids, opts)`           | 〃                                                  | chunked at the 100-row page cap, results in `ids` order      |
| `textSearch(plural, q, opts)`        | `GET /api/json/:plural/search[/published]`          | relevance-ranked; `customSort` sorts by custom fields        |
| `semanticSearch(plural, q, opts)`    | `GET /api/json/:plural/semantic-search[/published]` | cosine distance; empty without embeddings                    |
| `autocomplete(plural, prefix, opts)` | `GET /api/json/:plural/autocomplete[/published]`    | typo-tolerant, ≤ 10 suggestions                              |
| `search(q, opts)`                    | `GET /api/search`                                   | hybrid; visibility follows the credential                    |
| `artifact(type, slug, opts)`         | `GET /api/content/:type/:slug`                      | `surface`, `locale`, `asOf`; 503 retried once                |
| `contentAsOf(type, asOf, opts)`      | `GET /api/content/:type?as_of=`                     | what was published then                                      |
| `mintPreview(type, id)`              | `POST /api/content/:type/:id/preview-token`         | server side; `{token, url, expires_at, …}`                   |
| `preview(token)`                     | `GET /preview/:token`                               | one draft, signed 15-minute token                            |
| `schema(opts)`                       | `GET /api/schema`                                   | the live delivery schema; feed it to `emitTypes`             |
| `schemaComponents(opts)`             | `GET /api/schema?format=openapi`                    | the same schemas as OpenAPI 3.1 components                   |
| `resolvePath(path, opts)`            | `GET /api/resolve?path=`                            | `ok` / `moved` / `not_found` verdict; never throws a 404     |
| `menus()`                            | `GET /api/menus`                                    | every menu's key, name and locale                            |
| `menu(key, opts)`                    | `GET /api/menus/:key`                               | one resolved tree with live URLs                             |
| `locales()`                          | `GET /api/locales`                                  | default, locales, each locale's fallback chain               |
| `site()`                             | `GET /api/site`                                     | link-preview defaults; never sends the key                   |
| `related(type, slug, opts)`          | `GET /api/content/:type/:slug/related`              | semantically closest; empty when semantic search is off      |
| `openNow(type, slug, opts)`          | `GET /api/content/:type/:slug/open-now`             | whether the document's places are open at this moment        |
| `form(slug)`                         | `GET /api/forms/:slug`                              | fields, labels, types, honeypot name                         |
| `submitForm(slug, values, opts)`     | `POST /api/forms/:slug`                             | anonymous: never sends the key; 422 → `fieldErrors()`        |
| `imageUrl(media, opts)`              | `GET /media/:id/t/:ops`                             | builds the URL, no request; unsigned, sizes snapped          |
| `imageSrcset(media, opts)`           | 〃                                                  | `null` without dimensions; `signedImage*` twins take the key |
| `create(plural, attrs, opts)`        | `POST /api/json/:plural`                            | a draft; `:read_write` key, editor+                          |
| `update(plural, id, attrs, opts)`    | `PATCH /api/json/:plural/:id`                       | re-fires if published; editor+                               |
| `transition(plural, id, verb, opts)` | `PATCH /api/json/:plural/:id/<verb>`                | empty resource object; wrappers below                        |
| `submitForReview(plural, id)`        | `PATCH …/:id/submit-for-review`                     | draft → in_review; editor+                                   |
| `returnToDraft(plural, id)`          | `PATCH …/:id/return-to-draft`                       | in_review → draft; admin                                     |
| `publish(plural, id)`                | `PATCH …/:id/publish`                               | fires artifacts; admin                                       |
| `unpublish(plural, id)`              | `PATCH …/:id/unpublish`                             | purges artifacts; admin                                      |
| `delete(plural, id)`                 | `DELETE /api/json/:plural/:id`                      | reversible soft-delete; admin                                |
| `graphql(query, variables, opts)`    | `POST /gql`                                         | resolves to `data`; `errors` throw `KilnGraphQLError`        |

### Routing, navigation and forms

A headless front end's catch-all route asks what lives at the URL, then
renders it or redirects:

```ts
const at = await kiln.resolvePath(url.pathname, { locale });
if (at.status === "moved") return Response.redirect(new URL(at.to, url), 301);
if (at.status === "not_found") return notFound();

const [page, nav] = await Promise.all([
  kiln.artifact(at.type, at.slug, { locale: at.locale }),
  kiln.menu("main", { locale: at.locale }),
]);
```

`menu`, `related`, `openNow` and `resolvePath` take `locale`, plus `fallback: false` to
turn the site's fallback chain off and `fallbackLocale` to name one fallback.
The result's `locale` says which translation answered.

`site()` returns the site-wide values a page's link-preview tags fall back to
when a document's own `social` object leaves them out. It never sends the
client's key, and needs a server with `GET /api/site` (kiln_cms#3167):

```ts
const { site_name, twitter_site, social_image_url } = await kiln.site();
// twitter_site ("@handle") and social_image_url are null when unset
```

`submitForm` is anonymous by design and never sends the client's key. When it
relays a visitor's browser submission, pass the form's honeypot field
(`honeypot_field` in the schema) and `_kiln_rendered_at` through untouched, so
the server's spam checks see them. A filled honeypot is discarded and still
answers success, so never set it yourself.

A successful result can include `redirect_url`: where the form's admin wants
visitors to go next (kiln_cms#2264). It's a path or a full address, and it's
there only if the server's check passes. **The client never follows it; your
app decides.** A path belongs to the site showing the form. It must start
with one `/`, and still be on your site's origin after it's resolved. Follow a
full address only if its origin is on your app's own list. See
[Where to send the visitor next](https://github.com/The-Verscienta/kiln_cms/blob/main/docs/api.md#where-to-send-the-visitor-next)
for an example.

A form an admin splits with page breaks has more than one entry in the
schema's `steps` (kiln_cms#2266): `{ title, description, fields }`, in form
order, where `fields` names that step's fields from the schema's `fields`
(which never lists a page break). A form with no page break is one step, a
closed form has none, and older servers send no `steps` at all. Show one step
at a time if you like, but call `submitForm` once, at the end, with every
step's answers. See
[Split a form into steps](https://github.com/The-Verscienta/kiln_cms/blob/main/docs/forms.md#split-a-form-into-steps).

A field with `type: "file"` is a file upload (kiln_cms#2263), which the API
does not take: its `supported` is `false`, and `accept` and `max_bytes` say
what Kiln's own HTML form would take. Leave it out of `submitForm`: a value
sent under its name is refused on that field. A form with a `required` file
field can't be submitted through the API at all: `submitForm` throws
`KilnValidationError` (422), whose parsed `body` holds
`code: "file_upload_unsupported"` and whose `fieldErrors()` has `form`. Send the visitor to the form's own page
instead. Older servers send no `supported`. See
[Take a file on a form](https://github.com/The-Verscienta/kiln_cms/blob/main/docs/forms.md#take-a-file-on-a-form).

A form whose schema has a `challenge` asks for a human-verification check
(Cloudflare Turnstile, reCAPTCHA v2 or a plugin's, set up by the operator or
by the site itself, so read the provider and site key from each form).
Load `challenge.script_url`; when `challenge.onload_param` is set, append
`<onload_param>=<a global callback>` and wait for that callback before
rendering. Then call `window[challenge.global].render(element, options)` with
`challenge.render_options`, `sitekey: challenge.site_key` and, when
`challenge.action_option` is not `null`, `challenge.action` under that name.
Send its token under `challenge.field` (`_kiln_challenge`). The result's
`challenge` is then `"verified"`, or `"held"` when the submission was stored
for review instead of being acted on (no token, a page host the server does
not accept, or a provider it could not reach). A refused token throws `KilnValidationError`, with
`_kiln_challenge` in `fieldErrors()`: draw a fresh widget and resend. See
[Public forms](https://github.com/The-Verscienta/kiln_cms/blob/main/docs/human-verification.md#public-forms).

### Media uploads

Files enter the library over REST, not JSON:API — but they are **writes** like
any other: they need a `:read_write` key on an editor (or admin) account, throw
`KilnConfigError` before sending anything when the client has none (so an
upload never transfers the file just to be refused), and surface failures as
the same typed errors — a read-only key is a `KilnAuthError`.

| Method                                       | Endpoint                                         | Notes                                                |
| -------------------------------------------- | ------------------------------------------------ | ---------------------------------------------------- |
| `uploadMedia(file, opts)`                    | `POST /api/media`                                | multipart; `alt`, `caption`, `focalX`/`Y`, `tagIds`… |
| `importMediaFromUrl(url, opts)`              | `POST /api/media/import-url`                     | fetched server-side, public URLs only, ≤ 25 MB       |
| `updateMedia(id, changes)`                   | `PATCH /api/json/media-items/:id`                | metadata only; `addTagIds`/`removeTagIds` merge      |
| `uploadMediaDirect(file, opts)`              | `POST /api/media/uploads` → `PUT` → `…/complete` | straight to object storage, for large files          |
| `beginDirectUpload` / `completeDirectUpload` | the two legs of the above                        | when you do the `PUT` yourself                       |

```ts
const kiln = createClient({ baseUrl, apiKey: process.env.KILN_WRITE_KEY });

const item = await kiln.uploadMedia(file, { alt: "The kiln at dusk", focalX: 0.3 });
// item.processing === true → a video's metadata strip is still pending;
// item.url isn't live yet.
```

The server byte-sniffs every file — the name and `type` you send are not
trusted — and runs it through the same pipeline as the editor's media library
(metadata stripping, size caps, variants). `uploadMediaDirect` needs the server
on S3 storage with a private bucket; otherwise it throws `KilnHttpError` 501 and
`uploadMedia` is the route. Upload calls use `uploadTimeoutMs` (default five
minutes) rather than `timeoutMs` when no `signal` is passed.
| `sync(opts)` | `GET /api/sync` | snapshot, then upserts + deletes since `cursor` |
| `syncPage(cursor, opts)` | 〃 | one page, for streaming |

Dynamic (admin-created) types go through the shared `entries` surface:
`kiln.list("entries", { filter: { type_name: "product" } })`; their artifacts
are addressed by type name like compiled types
(`kiln.artifact("product", slug)`). The type registry itself is
`kiln.list("type-definitions", { filter: { name: "product" } })` — it needs an
editor-or-above key, and `include: ["field_definitions"]` adds each type's
custom-field schema.

To mirror the site — a build cache or search index — and learn what was taken
down as well as what changed, loop on `sync` and store its cursor:

```ts
const { items, cursor } = await kiln.sync({ cursor: stored }); // omit cursor the first time
for (const item of items) {
  if (item.op === "upsert") mirror.set(item.id, item.artifact);
  else mirror.delete(item.id); // unpublished, archived, deleted, locked or gated
}
stored = cursor;
```

It always reads the anonymous view, whatever `apiKey` is set, and a `delete`
never carries a body or a reason. A `400 invalid_cursor` means start over
without `cursor`.

## Image transforms

Kiln resizes, crops and re-encodes media on the fly at
`GET /media/:id/t/:ops` — e.g. `/media/<id>/t/w_828,ar_16:9,fm_auto,v_4b87b277`.
The builders take a flattened `media_item` (`id`, `url`, `focal_x`, `focal_y`,
`width`, `height` — what `kiln.list("media-items")` returns) and emit the
canonical URL, including a `v` version pin (a hash of the item's `url` and focal
point) that lets the server cache the result as `immutable`:

```ts
const src = kiln.imageUrl(media, { width: 800, aspectRatio: "16:9", format: "auto" });
// → https://cms.example.com/media/<id>/t/w_828,ar_16:9,fm_auto,v_…

const srcset = kiln.imageSrcset(media, { aspectRatio: "16:9", format: "auto" });
// → "…/t/w_256,ar_16:9,fm_auto,v_… 256w, …/t/w_384,… 384w, …" (null without dimensions)
```

Options: `width`, `height` (CSS px), `aspectRatio` (`"16:9"` or `[16, 9]`, instead
of `height`), `dpr` (1–3), `fit` (`cover` | `contain`), `crop` (`focal` |
`center` | `top` | `bottom` | `left` | `right`), `format` (`auto` | `jpg` | `png` |
`webp` | `avif`), `quality` (1–100). `format: "auto"` lets the server pick from
the browser's `Accept` header (AVIF when the operator enabled it, then WebP, then
the source format). The server never upscales, so a `srcset` describes each
candidate by the width it really renders at and drops the duplicates past the
source's own width. A `srcset` sets each candidate's width itself, so its
builders take `widths` (the candidate list) and throw `KilnArgumentError` for a
`width`. An invalid option throws `KilnArgumentError`
(`code: "invalid_argument"`, the message naming the option); the signed
builders reject with it.

**Unsigned vs signed.** Every distinct transform costs the server a render, so
**unsigned** URLs are held to an allowlist: widths and heights from a size ladder
(`DEFAULT_TRANSFORM_SIZES`, Next.js's default device and image sizes), and by
default aspect ratios `1:1 4:3 3:4 3:2 2:3 4:5 5:4 16:9 9:16 21:9` and qualities
`50 75 90`. The unsigned builders **snap `width`/`height` up** to the next rung
(pass `sizes` if the operator configured a different ladder); keep ratios and
qualities on their lists. **Signed** URLs may use any in-range value and are not
snapped:

```ts
const kiln = createClient({
  baseUrl: "https://cms.example.com",
  imageTransformKey: process.env.KILN_IMAGE_TRANSFORM_KEY, // server-side only!
});
const exact = await kiln.signedImageUrl(media, { width: 801, height: 451 });
const set = await kiln.signedImageSrcset(media, { widths: [300, 600, 1200] });
```

> **The signing key is a server secret.** `KILN_IMAGE_TRANSFORM_KEY` lets whoever
> holds it make the server render any size — sign on a server (SSR, a build
> step), never in code that ships to a browser. Signing uses WebCrypto
> (`globalThis.crypto.subtle`), hence the `await`.

On a client created without `imageTransformKey`, `signedImageUrl()` and
`signedImageSrcset()` throw `KilnConfigError` with
`code: "missing_image_transform_key"` before signing anything. The exported
`signedTransformPath()` and `signedTransformSrcset()` reject with the same
error for an empty key, and with `code: "webcrypto_unavailable"` in a runtime
without `globalThis.crypto.subtle` (Node 18 needs
`--experimental-global-webcrypto`). The key is checked first, so a missing one
rejects even for media of unknown size, which with a key resolves `null`.

The same builders are exported as pure functions returning paths —
`transformPath`, `transformSrcset`, `signedTransformPath`,
`signedTransformSrcset`, `transformVersion`, `snapTransformSize` — for callers
without a client. They reproduce the server's own builders byte for byte, a
promise the shared vectors in `test/fixtures/image_transform_vectors.json` hold
all three implementations (server, this SDK, the Elixir client) to.

## Verifying webhooks

`verifyWebhook` checks a delivery's `x-kilncms-webhook-signature`
(`t=<unix>,v1=<hex>`, an HMAC-SHA256 of `"<t>.<raw body>"`) against the
endpoint's signing secret. It refuses a `t` more than five minutes from your
clock, so a captured request can't be replayed later. It uses Web Crypto, so it
runs in Node 20+, Deno, Bun, Workers and browsers.

```ts
import {
  verifyWebhook,
  WEBHOOK_SIGNATURE_HEADER,
  type WebhookDelivery,
} from "@kiln-cms/client";

export async function POST(request: Request) {
  const raw = await request.text(); // the raw bytes, not a re-serialized parse
  const result = await verifyWebhook(
    process.env.KILN_WEBHOOK_SECRET!,
    raw,
    request.headers.get(WEBHOOK_SIGNATURE_HEADER),
  );
  if (!result.ok) return new Response(result.reason, { status: 400 });

  const { event, delivery_id, data } = JSON.parse(raw) as WebhookDelivery;
  // On content events, `data.affected` (AffectedDocument[]) names the
  // published pages that embed this one: invalidate those too.
  // delivery_id is stable across retries: remember it for the window to drop duplicates.
  return new Response(null, { status: 204 });
}
```

`result.reason` is `"malformed"`, `"expired"` or `"mismatch"`. Pass
`{ toleranceSeconds }` to widen or narrow the window. In a runtime without
`globalThis.crypto.subtle`, a header that parses and is within the window
rejects with `KilnConfigError` (`code: "webcrypto_unavailable"`).

### Editorial reads (editor-or-above key)

For tools _about_ the content — migrations, audit exports, launch dashboards —
not for a delivery site. Anonymous calls are a 401 and a viewer's key a 404.

| Method                                 | Endpoint                                                    | Notes                                                                                           |
| -------------------------------------- | ----------------------------------------------------------- | ----------------------------------------------------------------------------------------------- |
| `listRevisions(type, id, opts)`        | `GET /api/content/:type/:id/revisions`                      | newest first; `limit`, `cursor` (`meta.next_cursor`)                                            |
| `revision(type, id, versionId)`        | `GET /api/content/:type/:id/revisions/:version_id`          | the version's `changes` + full `snapshot`                                                       |
| `restoreRevision(type, id, versionId)` | `POST /api/content/:type/:id/revisions/:version_id/restore` | `:read_write` key; a read-only key is a 403; no `apiKey` throws `KilnConfigError`, nothing sent |
| `releases(opts)`                       | `GET /api/json/releases`                                    | read-only; `include: ["items"]`, `filter: {state}`                                              |
| `release(id, opts)`                    | `GET /api/json/releases/:id`                                | one release, `included` merged in                                                               |
| `releaseItems(opts)`                   | `GET /api/json/release-items`                               | `filter: { release_id }`                                                                        |

```ts
const editorial = createClient({ baseUrl, apiKey: process.env.KILN_EDITOR_KEY });

let cursor: string | undefined;
do {
  const page = await editorial.listRevisions("post", postId, { cursor });
  for (const rev of page.data) console.log(rev.inserted_at, rev.action, rev.changed_fields);
  cursor = page.meta.next_cursor ?? undefined;
} while (cursor);
```

A restore can land without some values, for example one whose field changed
since. `left_out` on its result lists them (`field`, `reason`, `message`); an
older KilnCMS doesn't send it.

## Writing content

The write methods drive Kiln's JSON:API write surface (see
[`docs/json-api.md` → Writing](../../docs/json-api.md#writing-330)). They need
a **`:read_write` API key** — editor-or-above to create, update and submit for
review; admin to return to draft, publish, unpublish and delete — and throw
`KilnConfigError` without sending anything when the client has no `apiKey`.
That key is the opposite of the `:viewer` key delivery reads want, so hold
separate clients rather than one widened key:

```ts
const kiln = createClient({ baseUrl, apiKey: process.env.KILN_READ_KEY }); // :viewer
const writer = createClient({ baseUrl, apiKey: process.env.KILN_WRITE_KEY }); // editor, :read_write
const admin = createClient({ baseUrl, apiKey: process.env.KILN_ADMIN_KEY }); // admin, :read_write

// Always created as a draft, attributed to the key's owner.
const post = await writer.create("posts", {
  title: "Written over the API",
  slug: "hello-api",
  body_markdown: "# Hello\n\nFrom the SDK.", // or block_tree: [...], not both
  tag_ids: [newsTagId],
});

// Only what you send changes. `tag_ids` REPLACES the set; merge with
// add_tag_ids / remove_tag_ids instead (not both styles in one call).
await writer.update("posts", post.id, { add_tag_ids: [featuredTagId] });

await writer.submitForReview("posts", post.id);
await admin.publish("posts", post.id); // fires the artifacts
await admin.delete("posts", post.id); // reversible soft-delete
```

- The first argument is the plural route, as for reads. The JSON:API `type`
  the server validates is derived from it (`entries` → `entry`); pass
  `{ type: "person" }` for an irregular plural.
- A dynamic-type entry is created on `"entries"` with its
  `type_definition_id` — look it up with
  `kiln.one("type-definitions", { name: "product" })` (editor-or-above key).
- Editing published content re-fires its artifacts; draft edits do not.
- When rewriting a body with `block_tree`, echo each block's `_id` (read them
  with `fields: { post: ["block_ids"] }`) so the server can tell an edit from
  a replacement.
- `transition(plural, id, verb)` takes any verb (`"publish"`,
  `"submit_for_review"`, …) and kebab-cases it into the route, so a verb a
  newer server adds is reachable before a client release names it.

### Submitting drafts for review: a `:draft_write` key

A service that only sends content in for a person to review (user-submitted
articles, imported listings) should hold a **`:draft_write`** key instead of a
`:read_write` one (a Kiln server newer than 1.8, kiln_cms#2273). It may
`create()`, and `update()` a draft its account authored while it is still a
draft — nothing else: every transition (`submitForReview` included), `delete`,
a live or someone else's document, tags, categories and all media calls throw
`KilnAuthError` (403). Pass `onBehalfOf` on the create to record which of your
users the draft is for:

```ts
import { createClient, type ContentProvenance, type Item } from "@kiln-cms/client";

// A viewer-tier service account's :draft_write key.
const drafts = createClient({ baseUrl, apiKey: process.env.KILN_DRAFT_KEY });

const draft = await drafts.create<Item & ContentProvenance>(
  "posts",
  { title: "Reader tip", slug: "reader-tip" },
  { onBehalfOf: "user-42" },
);
draft.on_behalf_of; // "user-42"
draft.created_via_key_name; // the key's name
```

`onBehalfOf` becomes the `X-Kiln-On-Behalf-Of` header. Kiln stores it on the
draft beside the key's id and name so a reviewer sees who it was for; it is
never authorization, and any other key's request ignores it. The three
`ContentProvenance` attributes are returned only to editors, admins and the
key that created the draft; everyone else's reads lack them, which is why each
is optional. See
[`docs/headless-consumer-guide.md`](../../docs/headless-consumer-guide.md#submitting-drafts-from-your-app-the-draft_write-key).

## GraphQL

```ts
const { postBySlug } = await kiln.graphql<{ postBySlug: { title: string } | null }>(
  `query ($slug: String!, $locale: String!) { postBySlug(slug: $slug, locale: $locale) { title } }`,
  { slug: "hello-world", locale: "en" },
);
```

A minimal helper, not a GraphQL client: it posts `{query, variables,
operationName?}` to `/gql`, sends the API key if the client has one (the
published-content queries need none), resolves to `data`, and throws
`KilnGraphQLError` (`graphqlErrors`, partial `data`) when the response has a
top-level `errors` array with at least one error object. `{"data": null}` with
no errors resolves `{}`. Any other 2xx body (`{}`, `null`, `[]`,
`{"data": 1}`, `{"errors": []}`) is not an answer to the query, and throws
`KilnUnexpectedBodyError`. No codegen, no cache. Ash **mutations** report a
refused write inside `data` — the payload's own `errors` field next to
`result: null` — so select `errors { message code }` on mutations and check it.

## Errors

Everything the client throws is a `KilnError` (`status`, `code`, the JSON:API
`errors` array, `retryAfter` in seconds). HTTP failures are a `KilnHttpError`
(`status`, `url`, parsed `body` — unchanged from 0.1, so `isKilnHttpError(err)`
still narrows) refined by status:

| Class                     | When                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                           |
| ------------------------- | -------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------- |
| `KilnAuthError`           | 401 (no/invalid/expired key) · 403 (the key's owner lacks the right — a `:read` key writing, an editor publishing)                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                             |
| `KilnNotFoundError`       | 404                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                            |
| `KilnValidationError`     | 400 / 422 — `pointers` (`/data/attributes/slug`) and `fieldErrors()`. AshJsonApi answers most attribute errors with 400, not 422                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                               |
| `KilnConflictError`       | 409 — a transition from the wrong state (`code: "invalid_state_transition"`, `currentState`) or a lost race (`code: "conflict"`; a revision restore that loses one keeps `invalid_state_transition`)                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                           |
| `KilnRateLimitError`      | 429 — wait `retryAfter` seconds                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                |
| `KilnServerError`         | 5xx (a 503 may carry `retryAfter`)                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                             |
| `KilnNetworkError`        | no response at all (DNS, refused, TLS), or the body broke off mid-read; the original error is `cause`                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                          |
| `KilnUnexpectedBodyError` | a 2xx whose body isn't JSON (a proxy's, CDN's or captive portal's HTML page), is empty, or is JSON of the wrong shape for the call (`null` or `{}` where a document, a sync page or a `{data: …}` envelope was due; a `graphql()` answer with neither a `data` object or `null` nor a plain object (not an array) in `errors`), `code: "unexpected_body"`; the first 1 KiB of the text is `body`. For a body that isn't JSON the `SyntaxError` is `cause`; for the wrong shape the message ends "a JSON body of the wrong shape" and there is no `cause`. An empty body is `body: ""` with no `cause`, and only a content or media write accepts one (`delete()` resolves; the others throw `KilnError` `empty_response`). `{"data": []}` is not the wrong shape: it is an empty result. Not a `KilnHttpError` |
| `KilnGraphQLError`        | `/gql` answered with top-level `errors`                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                        |
| `KilnConfigError`         | refused client-side — a write (`restoreRevision` included) with no `apiKey` (`code: "missing_api_key"`); a signed image URL with no `imageTransformKey`, or an empty key passed to a signed builder (`code: "missing_image_transform_key"`); signing an image URL, or `verifyWebhook()`, without WebCrypto (`code: "webcrypto_unavailable"`)                                                                                                                                                                                                                                                                                                                                                                                                                                                                   |
| `KilnArgumentError`       | refused client-side — an invalid argument or option, `code: "invalid_argument"`: an image-transform builder given an empty `media.id`, a width, height, quality or `dpr` out of range, an unknown `fit`/`crop`/`format`, a malformed `aspectRatio`, `height` with `aspectRatio`, or an empty `sizes` ladder. The message names the option                                                                                                                                                                                                                                                                                                                                                                                                                                                                      |

Aborts are not wrapped: a `signal` (or the client's timeout) rejects with the
platform's `AbortError` / `TimeoutError`, exactly as `fetch` does. The API key
is only ever sent as the `Authorization` header — no error carries it.

```ts
try {
  await admin.publish("posts", id);
} catch (error) {
  if (error instanceof KilnConflictError && error.currentState === "published") return;
  throw error;
}
```

## Releasing

Publishing runs from `.github/workflows/release-clients.yml`, triggered only
by a tag named `client-js-vX.Y.Z` (it cannot match the core's `vX.Y.Z` release
tags). The workflow checks the tag equals `package.json`'s `version`, runs the
same lint/build/test/`astro check` gate as CI, `npm pack`s the package, and —
after approval in the `npm` environment — attests the tarball's build
provenance and publishes that same tarball with
`npm publish --provenance --access public`.

1. Bump `version` in `package.json` (then `npm install --package-lock-only`
   here and in `examples/astro-blog`, whose lockfile records it), add a
   `CHANGELOG.md` entry, and merge.
2. Tag the merge commit `client-js-vX.Y.Z` and push the tag.
3. Approve the run in the `npm` environment.

One-time setup a maintainer must do before the first run can succeed:

- **npm:** create the `@kiln-cms` organization (the scope) on npmjs.com — a
  free org is enough for public packages — and a granular access token with
  publish rights to it.
- **GitHub:** create an environment named **`npm`** (Settings →
  Environments), add required reviewers, and store the token there as the
  environment secret **`NPM_TOKEN`**.

`prepublishOnly` runs lint, typecheck, build and test, so even an accidental
`npm publish` from a checkout has to pass the gate first. That is why this
package has no `.npmrc` with `ignore-scripts=true`, as the repository's other
npm projects do: the setting would skip `prepublishOnly` too. CI and the
release workflow install with `npm ci --ignore-scripts` instead.

## Development

```bash
npm install --ignore-scripts
npm run build      # tsc → dist/
npm test           # vitest
npm run lint       # eslint + prettier --check
```
