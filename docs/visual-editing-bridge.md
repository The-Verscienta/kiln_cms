# Visual-editing bridge (external front ends)

Kiln can give an **external** headless front end (Next, Astro, SvelteKit, a
mobile web view — anything rendering from Kiln's read APIs) a Sanity
Presentation-style **in-context editing** overlay: hover a rendered value, click,
and land in the Kiln editor focused on exactly that field. This is issue
[#355](https://github.com/The-Verscienta/kiln_cms/issues/355); it builds on the
write-capable headless API ([#330](https://github.com/The-Verscienta/kiln_cms/issues/330)).

> **The structural caveat (read this first).** Kiln does **not** render your
> external front end, so it cannot know which DOM element maps to which field on
> its own. Your front end must **opt in**: load `bridge.js` and render the
> *annotated preview* in edit mode. This is inherent to headless — every CMS
> (Sanity stega, Storyblok bridge, Tina) has the same requirement. For Kiln's
> **own** LiveView site, in-context editing needs no bridge — it ships natively
> ([#354](https://github.com/The-Verscienta/kiln_cms/issues/354), `/editor/site/:type/:slug`).

## How it fits together

```
   external front end                         Kiln
 ┌─────────────────────┐   annotated read   ┌──────────────────────────┐
 │ renders JSON +       │ ◀───────────────── │ GET /api/visual-editing/ │
 │ bridge.js overlay    │  (stega-encoded)   │   :type/:slug            │
 │                      │                    │                          │
 │ click → deep-link ───┼──────────────────▶ │ /editor/site/:type/:slug │
 │                      │                    │   ?focus=<block_id>      │
 │ writes ──────────────┼──────────────────▶ │ PATCH /api/json/:type/:id│  (#330)
 │ onUpdate ◀───────────┼──────────────────  │ WS /ws/bridge (live push)│
 └─────────────────────┘                     └──────────────────────────┘
```

Four moving parts, all first-party:

1. **Addressing metadata.** The fired `:json` artifact carries each block's
   stable `_id` and the document `id` (always on — non-sensitive, also handy as
   React keys). The **annotated** preview additionally **stega-encodes** each
   editable string with its full address `{type, id, slug, field, block}` — an
   invisible run of Unicode Tag characters appended to the value. The visible
   text is unchanged; the invisible tail rides into your DOM, so the overlay can
   recover the field at the point of a click with no markup from you.
2. **`bridge.js`** — a dependency-free overlay you embed. It decodes the stega
   (or reads explicit `data-kiln-*` attributes), outlines editable regions, and
   on click deep-links to the Kiln editor. Served at `/bridge.js`.
3. **The deep-link round-trip.** A click opens `/editor/site/:type/:slug?focus=<block_id>`;
   the Kiln editor scrolls to and focuses that block. Edits write through the
   #330 API and re-fire.
4. **Live push (optional).** `bridge.js` can open `wss://…/ws/bridge` to receive
   `update` frames when an editor changes the content, and fire your `onUpdate`
   callback so the page re-fetches and re-renders.

## Integrating your front end

### 1. Load the bridge (edit mode only)

Only load it for editors previewing the site — never in production for end
users. A typical gate: a `?kilnPreview=1` query param or a preview cookie.

```html
<script
  src="https://cms.example.com/bridge.js"
  data-kiln-host="https://cms.example.com"
  data-kiln-preview-token="SFMyNTY…"  <!-- minted server-side for this document -->
  data-kiln-auto>                    <!-- enable edit mode on load -->
</script>
```

The bridge needs a credential only to see a **draft**: the live-preview socket
and `fetchPreview` both read, and without one they see published content only.
Give it a **preview token**. Don't give it an API key.

- **A preview token (recommended).** Your front-end *server* mints one for the
  document it is rendering with `POST /api/content/:type/:id/preview-token`
  (see [api.md → Preview tokens](api.md#preview-tokens)), using an editor's
  **`:read`** key that never leaves the server, and writes the token into the
  page. The browser then holds a credential that is **read-only**, opens **one
  document**, and expires in **15 minutes**. If it leaks, it exposes that one
  draft briefly and nothing else.
- **An API key (`data-kiln-api-key`), still accepted.** A `:read` key on an
  editor's account works (never a `:read_write` key: the bridge only reads).
  But it is a standing credential that sees **every** draft until someone
  revokes it, and in the browser anyone can read it from the page source. Use
  it only where no server can mint tokens, such as a static edit-mode build,
  and never in the public site. Once the key is revoked or expires, the bridge
  stops working altogether, published documents included: any open live socket
  closes within one re-check interval (#3521), its next live-socket connect is
  refused, and `fetchPreview` gets `401` (#2870). Replace the key, or remove
  `data-kiln-api-key` to read published content only.

When both are configured, the bridge sends only the token.

### Preview tokens and long edit sessions

A token lasts 15 minutes, and an editing session can last an afternoon.
Neither side extends the token: `PreviewToken` tokens are stateless and cannot
be renewed. The front end **re-mints** instead and hands the bridge the new
token. Both surfaces enforce the lifetime:

- the annotated read answers `404 invalid_preview` to an expired token, never
  a fall-back to the published page, so a lapsed token is noticed;
- the live socket re-verifies its token every 30 seconds (the #775 re-check)
  and **closes once the token has expired**. `bridge.js` reconnects on close
  with whatever token it holds by then. A leaked token therefore streams for
  at most 15 minutes plus one check interval, not for as long as a tab stays
  open.

Two refresh patterns, and most front ends use both:

1. **Re-mint per render.** Every server render of an edit-mode page mints a
   fresh token and writes it into `data-kiln-preview-token`. A front end that
   re-renders on each `onUpdate` (e.g. `router.refresh()` in Next.js) gets a
   new token each time an editor saves, which needs no extra code:

   ```js
   // app/[...slug]/page.tsx (server): runs on every draft-mode render
   // `kiln` is a @kiln-cms/client instance holding an editor's :read key, server-only
   const { token } = await kiln.mintPreview(doc.type, doc.id)
   // …render <script src=…/bridge.js data-kiln-preview-token={token} data-kiln-auto>
   ```

   Then hand the new token to the bridge after each refresh. Call
   `KilnBridge.setPreviewToken(t)` with the value from the new render, since
   the script tag is not re-executed.

2. **Re-mint on an interval.** An editor can leave a tab open without saving
   anything. For that case, have the page ask a small endpoint on your own
   server for a new token well inside the 15 minutes:

   ```js
   // Client side. /api/kiln-preview-token is YOUR route: it mints with the
   // server-held key and returns only {token}.
   setInterval(async () => {
     const r = await fetch(`/api/kiln-preview-token?type=post&id=${doc.id}`)
     if (r.ok) KilnBridge.setPreviewToken((await r.json()).token)
   }, 10 * 60 * 1000)   // 10 min, inside the 15-minute lifetime
   ```

   Gate that route on your own edit-mode session. It mints a draft credential
   for whoever calls it.

`setPreviewToken` does not interrupt an open socket. The socket keeps its old
token until the server closes it at that token's expiry, then reconnects with
the new one. A socket that is already down (refused, or backing off after
refusals) reconnects immediately. If refusals continue through eight retries
(about two minutes of backoff, from 1 second doubling up to 30), the bridge
stops retrying until it is given a new token or `connect` is called again, so
an abandoned tab does not retry forever. When it stops it logs one warning to
the browser console:

```text
KilnBridge: the live preview connection kept being refused or failing; giving up. Check the API key or preview token (or whether the CMS was briefly unavailable), then call connect() or setPreviewToken().
```

It means the socket's credential was refused every time (an expired token, a
revoked or expired API key), or the CMS could not be reached or could not check
the credential for that whole time. The credential itself is never printed.
A refused `kiln_` API key leaves nothing in the CMS's metrics, so this warning
is the place to look when live updates stop.

### 2. Render the annotated preview in edit mode

In edit mode, fetch content from the annotated route instead of the public
artifact, so the stega addresses are present and drafts are visible:

```
GET /api/visual-editing/<type>/<slug>
x-kiln-preview-token: SFMyNTY…     # token for this document → its draft
Authorization: Bearer kiln_…        # (or) editor key → draft; neither → published
```

Render its strings as-is (the stega is invisible). That's all — hovering now
outlines editable regions, and clicking opens the editor.

The `bridge.js` helper does the fetch for you:

```js
const doc = await window.KilnBridge.fetchPreview("post", "hello-world")
// render doc.title, doc.blocks, … exactly as your public renderer does
```

**On a site with more than one language, name the language you are rendering**:
`fetchPreview("post", "hello-world", "fr")`, or `?locale=fr` on the route.
Variants of a document share a slug, and without a language Kiln has to choose
([Which language you get](#which-language-you-get)).

### 3. (Optional) live updates

```js
window.KilnBridge
  .onUpdate(() => rerenderFromKiln())   // e.g. router.refresh() in Next.js
  .connect("post", doc.id)              // watch this document
```

### 4. (Optional) explicit annotations instead of stega

If you'd rather not rely on invisible characters (e.g. for images or wrapper
elements, where there's no text to encode), annotate elements yourself from the
`_id`s in the JSON:

```html
<img src="…"
     data-kiln-type="post" data-kiln-id="<doc id>" data-kiln-slug="hello-world"
     data-kiln-field="url" data-kiln-block="<block _id>">
```

Add `data-kiln-locale="<locale>"` on a multilingual site, so the editor opens
the right variant of the slug. Prose inside an item list takes
`data-kiln-item="<position>"` and `data-kiln-key="<item key>"` as well (see the
[stega payload](#the-protocol-for-other-clients)).

`bridge.js` reads `data-kiln-*` in preference to stega.

## The `window.KilnBridge` API

| Method | What it does |
|--------|--------------|
| `configure({host, previewToken, apiKey})` | Override script-tag config. |
| `setPreviewToken(token)` | Swap in a freshly minted token. The live socket reconnects with it (see [long edit sessions](#preview-tokens-and-long-edit-sessions)). |
| `enable()` / `disable()` | Turn the click-to-edit overlay on/off. |
| `onUpdate(cb)` | Register a callback fired on a live `update` push. |
| `connect(type, id)` | Open the live-preview socket for a document. The socket reconnects after the server closes it. |
| `disconnect()` | Close the live-preview socket and stop reconnecting. |
| `fetchPreview(type, slug, locale?)` | Fetch the annotated preview JSON with the token, or else the key. Pass `locale` on a multilingual site ([which language you get](#which-language-you-get)). When the request fails, the promise rejects with the HTTP status number only; the error's `code` is in the response body, which you can read in the browser's network panel. |
| `decode(text)` / `clean(text)` | Stega decode / strip (mirrors the server). |

## The protocol (for other clients)

- **Stega payload** (per encoded string): `{type, id, slug, locale?, field,
  block?, item?, key?}` — `block` is present for a block field, absent for a
  document scalar. `item` and `key` (#3384) are present only on prose inside
  an item list: `field` is the list field (`items`, `steps`, `images`,
  `panels`), `item` the item's zero-based position in that array as
  delivered, and `key` the item key holding the value (`question`, `alt`, …).
  For example, a FAQ answer carries
  `{…, field: "items", block: "<block _id>", item: 2, key: "answer"}`. The
  keys are additive: a client that reads only `field` and `block` still opens
  the right block. The position is the one in the payload you decoded, so
  re-fetch after an edit that adds, removes or reorders items (the bridge
  does, on save). Explicit annotations take the same two keys as
  `data-kiln-item` and `data-kiln-key`. As with every encoded value, run an
  item string through `KilnBridge.clean()` before you use it as a key, an
  anchor id or a length, or compare it with another value: two items with the
  same visible text carry different payloads. Wire format
  is documented in `KilnCMS.VisualEditing.Stega`; `bridge.js` has a matching JS
  decoder (verified cross-language).
- **Annotated read:** `GET /api/visual-editing/:type/:slug` → the `:json`
  artifact shape, rendered live from the working copy
  (`{id, type, title, slug, locale, custom_fields, blocks, …}`) with prose
  stega-encoded.
  Only the title, a block's plain-text translatable fields (heading text,
  image alt, video title and caption, …), the declared prose keys of each item
  in an item list (FAQ questions and answers, how-to step names and text,
  gallery `alt` and `caption`, accordion panel titles and content, and a plugin
  block's `translatable: [...]` keys) and Portable Text spans are encoded.
  URLs and identifiers are never encoded (`src`, `poster`, `captions_url`,
  `download_url`, `resolved_url`, `media_id`, `filename`, `form_slug`, `_id`),
  nor is any value that reads as a URL, a path, a UUID or an identifier-like
  token, so a front end can use them as they arrive. Plain-string
  custom-field values are encoded block-less (`{type, id, slug, field}`)
  under the same value check; JSON-encoded structures and non-strings are
  left untouched. `no-store`; draft visibility
  follows the caller's credential. A preview token (the `x-kiln-preview-token`
  header, or `?preview_token=` for a client that cannot set headers) reads its
  own document's working copy. The route's type and slug must be that
  document's, the host must be the token's site, and `?locale=`, if given,
  must be the document's. Any mismatch, and an expired or tampered token, gets
  `404` with code `invalid_preview`. A presented token is the only credential
  consulted. Without a
  token, `?locale=` picks the language, and
  [Which language you get](#which-language-you-get) says what happens when it is
  absent. A database outage is `503` `temporarily_unavailable` with
  `Retry-After: 2`, not a `404`: retry it, and don't treat the document as
  missing.
- **Live push:** `WS /ws/bridge?type=&id=&preview_token=` (or `&api_key=`) →
  JSON frames `{event: "update", type, id, title, excerpt}`. `title` and
  `excerpt` are the editor's unsaved values, so only a preview-token
  connection, or a key whose owner is an editor or admin on this site, gets
  them; anyone else gets `{event: "update", type, id}` and re-fetches with its
  own credential. A refused connect is a `403` at the handshake. The connect
  is refused:
  - before any credential is looked at, when the client's address is blocked
    on this site (`/editor/ip-blocks`), has made 300 connects in the last
    minute (the `bridge_join` rate-limit bucket), or, under
    `TENANT_STRICT_HOST`, the host is not one of this deployment's sites; and
    when `type` names no content type on this site or `id` is missing;
  - when a `preview_token` does not name this `type`/`id` on this host's site,
    has expired, or is not a string (`preview_token[]=…`). A present
    `preview_token` is the only credential consulted; the server never falls
    back to `api_key` or to anonymous;
  - when an `api_key` beginning `kiln_` does not authenticate: unknown,
    revoked, expired, owned by an erased account, scoped beyond what this
    release knows, or not checkable at that moment (a brief database error).
    This is always refused, as the same key is a `401` over HTTP (#2870);
  - when an `api_key` is anything else (a JWT, which this socket never
    accepts, garbage, an empty string, `api_key[]=…`), unless the operator set
    `KILN_API_REJECT_INVALID_BEARER=false`, under which it connects as
    anonymous. Each such connect is counted on
    `[:kiln_cms, :api, :invalid_bearer]` with `surface: :bridge`, refused or
    not ([observability.md](observability.md#refused-api-credentials));
  - when the key's owner (or, with no `api_key` at all, the anonymous caller)
    can't read the document. Anonymous sees published documents only.

  The server closes the connection when its periodic re-check (every 30
  seconds) refuses: when a preview token expires, when the document leaves the
  watcher's reach, or — for an `api_key` connection — when the key itself is no
  longer valid. The re-check re-reads the key fresh by id each interval and
  runs it through the same validity check sign-in uses (#3521), so a key that
  **expires** mid-stream, or is revoked by a path that broadcasts nothing (a
  `revoked_at` written straight to the row, or an eviction broadcast lost
  crossing nodes), stops streaming within one interval. Revoking or rotating a
  key through its normal action closes its connections **at once**, as does any
  account-wide change that reaches the key's owner (signed out everywhere, a
  role or membership changed). `bridge.js` reconnects after each close, and that
  connect runs every check above again.
- **Deep-link:** `/editor/site/:type/:slug?focus=<block_id>` (in-context editor,
  block-level). Locale variants share a slug, so the bridge also passes
  `locale=` from the stega payload (#1104), and so do the content editor's own
  links in (the toolbar's **Visual** button and each preview block's **Edit**,
  since #2758). Without `locale=` (an older bridge, a hand-typed URL) the
  in-context editor opens the slug's variant when it is the one variant of
  that slug you can read, in whatever locale it is (#3370): a slug that exists
  only in `fr` opens the `fr` record, and the edit bar shows its locale code. "One"
  counts the variants *you* can read, so an editor who cannot read a slug's
  other variants opens the one they can. When you can read variants in more
  than one locale it sends you back to `/editor` with *This content exists in
  more than one language. Open it from its editor and choose Visual there.*
  rather than guess. Send `locale=` from your own deep links. The structured editor
  accepts the field-level twin:
  `/editor/content/:type/:id?focus=<field>` scrolls to, opens (if collapsed),
  pulses, and focuses that field's input — `<field>` is a custom field's `name`
  or a core field (`title`, `slug`, `excerpt`, `seo_title`, …). Unknown fields
  are ignored. Useful when a front end's content lives in custom fields rather
  than blocks, where the in-context editor has nothing to show.
- **Bridge click routing:** a payload with `block` opens the in-context editor
  (`/editor/site/:type/:slug?focus=<block_id>`); a block-less payload other than
  `title` opens the structured editor field-focused
  (`/editor/content/:type/:id?focus=<field>`). `title` stays on the in-context
  editor, which edits it inline natively.
- **postMessage:** when `bridge.js` runs inside a parent frame, a click posts
  `{source: "kiln-bridge", event: "edit", payload, url}` to `window.parent`
  instead of opening a tab — the hook a future Kiln "Presentation" console (a
  Kiln-hosted iframe of your site) will consume.

### Which language you get

Locale variants of a document share a slug, so a slug alone can name several
documents. The annotated read decides like this:

| Request | Answer |
|---------|--------|
| `?locale=fr` | The `fr` variant, or `404` `not_found`. There is no fallback to another language. |
| No `locale`, and you can read the default-locale variant | The default-locale variant, however many others there are. |
| No `locale`, and the only variant you can read is in another language | That variant. The answer is `200` in that language. |
| No `locale`, and you can read several, none in the default locale | `404` `ambiguous_locale`. Send `?locale=`. |
| A preview token and no `locale` | The token's own document, whatever its language. |

The default locale is the installation's (`KilnCMS.I18n.default_locale/0`, `en`
unless configured). "Can read" follows the caller's credential, so the answer
never tells a caller about a variant it may not see: with a published `fr` and
a draft `en`, an anonymous caller gets `fr`.

If you send no `locale`, **compare the response's `locale` with the language of
the page you are rendering**. A slug that exists only in French answers `200`
with the French document. Before
[#3886](https://github.com/The-Verscienta/kiln_cms/issues/3886) it was a `404`.

The ambiguous answer is:

```json
{
  "errors": [
    {
      "status": "404",
      "code": "ambiguous_locale",
      "detail": "This content exists in more than one language, and none is the site's default. Name one with `?locale=`.",
      "source": { "parameter": "locale" }
    }
  ]
}
```

The two editors (the in-context editor and the
[Presentation console](#which-language-the-console-opens)) are stricter. They
save, so with several readable variants they ask for a language even when one of
them is the default.

## Security

- **Drafts require a preview token or an API key; writes require a key.** A
  preview token reads one document's draft for 15 minutes. What a key *reads*
  follows its owner's role (an editor's `:read` key sees drafts), and only a
  `:read_write` key can write, through the write API (#330). An anonymous
  caller sees only published content.
- **Cross-origin is off by default.** The annotated read, the write API, and the
  live-preview socket are all gated by the shared **`CORS_ORIGINS`** allowlist
  (the socket via `check_origin`). Set it to your front end's origin(s).
- **Feature flag.** `VISUAL_EDITING_ENABLED=false` turns the whole surface off
  (`/api/visual-editing/...` 404s; the socket refuses).
- **Keep the editor key on a server.** Mint preview tokens with it there and
  give the browser the token. Load `bridge.js` only in the edit-mode build.

> **Deploying this?** See [deploy-write-visual-editing.md](deploy-write-visual-editing.md)
> — the operator checklist (audit `:read_write` keys; set `CORS_ORIGINS` +
> `PRESENTATION_PREVIEW_URL`; no migration/POOL_SIZE change).

## The Presentation console (side-by-side editing)

Beyond the deep-link, Kiln ships a **Presentation console** at
`/editor/presentation/:type/:slug` (editor/admin) — your front end framed on the
left, an inline field editor on the right, Sanity Presentation-style.

Point Kiln at your front end with a URL template (the origin is derived from it
for `postMessage` validation):

```
PRESENTATION_PREVIEW_URL="https://front.example.com{path}?kilnPreview=1"
```

Placeholders: `{path}` (the locale-prefixed public path, e.g. `/blog/hello`),
`{type}`, `{slug}`, `{locale}`. A bare base URL gets `{path}` appended. Your
front end serves that URL with `bridge.js` in edit mode (the `?kilnPreview=1`
flag is yours to gate on).

### Which language the console opens

Add `?locale=` to the console's address on a multilingual site:
`/editor/presentation/post/hello-world?locale=fr`. Without it:

- if you can read one variant of the slug, that one opens, whatever its
  language;
- if you can read several, the console opens none of them, even when one is the
  default locale's. It sends you back to `/editor` with *This content exists in
  more than one language (en, fr). Add the one you want to the end of the
  Presentation address, for example ?locale=fr.* The variants of a
  document can share block ids, so opening the wrong one could save your edit
  into the wrong language.

Two other messages also send you back to `/editor`. *No such content to edit.*
means the slug has no variant you can read, or none in the language you named.
*Couldn't open this content just now. Please try again in a moment.* means the
database did not answer; the content may well be there.

`PRESENTATION_PREVIEW_URL` does not choose the language. Kiln fills in `{path}`
and `{locale}` from the document the console has already opened. They do matter
for what the frame shows: `{path}` starts with the language (`/fr/blog/hello`)
except in the default locale, and `{locale}` is always the bare code. A template
that uses only `{type}` and `{slug}` gives your front end the same URL for every
language. Read the language from the URL and pass it on as
`fetchPreview(type, slug, locale)`. If the frame renders another variant than
the one the console opened, a click in it opens no field and only offers **Open
the full editor**.

### Editing in the console

The loop: click a region in the framed site → `bridge.js` `postMessage`s the
field up to the console (origin-validated) → the console opens that block's
field in the right pane → edit (same contenteditable hooks as in-context
editing) → **Save** writes through Ash (`:update`, policies + PaperTrail native)
→ the console broadcasts on the preview topic, so `bridge.js` (over `/ws/bridge`)
re-fetches and the frame updates. No deep-link tab needed.

After a **Save** the open pane is re-read from the saved record: a text or
rich-text block shows what was stored and stays open for more typing, and a
title or excerpt input shows the saved value. A Save that fails (*Could not
save. Please try again.*) or meets a newer edit (*This content changed
elsewhere. Reload before saving.*) leaves the pane as it was; **Reload**
fetches the latest and closes it. Before 1.13 the pane kept showing the
pre-save text after a Save, and the next keystroke wrote that old text back
(#2759).

If a temporary role ends while the Presentation console or the in-context
editor is open, the page stays, unsaved edits included, as long as your own role
may edit the document. Otherwise it closes and unsaved edits are lost. While
either page shows *We can't check your access right now. Nothing is being saved
until we can, so keep this page open.*, what you type is not taken in: wait
until the notice has gone, make the edit again, then **Save**. If the notice came
because Kiln couldn't read your access in the middle of your work, text already
on screen is kept, and the in-context editor saves it by itself. See
[What happens to an open page when a temporary role ends](account-administration.md#what-happens-to-an-open-page-when-a-temporary-role-ends).

### Preview iframe sandbox (#1059)

The preview `<iframe>` always carries a `sandbox` attribute. Whether it also
gets `allow-same-origin` depends on whether `PRESENTATION_PREVIEW_URL` resolves
to the **same origin as the console**:

| Preview origin | `sandbox` | Cookies in the frame | Can reach console DOM |
|---|---|---|---|
| Same as `/editor/...` | `allow-scripts` | No (opaque origin) | No |
| Separate front-end host | `allow-scripts allow-same-origin` | Yes, for that host | No (SOP) |

Same-origin is the configuration `docs/deploy-write-visual-editing.md` walks
through when Kiln's own delivery *is* the front end. Without the restrictive
sandbox, delivery scripts (including code injection or stored XSS) would share
the console's origin and reach its DOM in the signed-in editor's browser.

**Cookie consequence:** a same-origin preview cannot show gated or member-only
content as the signed-in user — the frame is anonymous. Point
`PRESENTATION_PREVIEW_URL` at a separate front-end origin if authenticated
preview matters. The console shows a banner when it detects the same-origin case.

The click-to-edit bridge still works: opaque frames post with origin `"null"`,
and the `PresentationFrame` hook accepts that when it deliberately sandboxed
without `allow-same-origin`, using `event.source === contentWindow` as the
real guard.

The console edits the inline block fields (heading / quote / rich-text, same as
#354) **and** the document **title** (click the rendered title). Rich-text is
fully clickable — every word carries its block's address (see below). Other
fields (SEO, custom fields) offer an "Open the full editor" link.

## What's covered

- **Rich-text is stega-encoded per span**, so a click anywhere in a rich-text
  region resolves to its block. (The edit round-trip still opens the whole
  rich-text block — Portable Text spans have no stable key.)
- **Live push works for every content type**, compiled (page/post) and the
  dynamic entry tier alike — the bridge socket subscribes to the same
  `content_preview:<type>:<id>` topic the editor broadcasts on, keyed by the
  public type name.
- **Console scalar editing** covers `title` today.

## Limitations & follow-ons

- **Console scalar editing** is `title` only; `excerpt` works when the front end
  annotates it, and SEO/custom fields route to the full editor (they aren't
  rendered as clickable body text). Custom fields are stega-annotated on the
  preview read, so a click on one lands the structured editor focused on that
  field — in-place editing of custom fields on the front end itself remains a
  follow-on.
- **Rich-text editing granularity** is block-level, not per-span (spans lack
  stable keys); the whole block opens in the editor.
- **Item lists** (FAQ items, how-to steps, gallery images, accordion panels)
  are click-to-edit since #3384, and their payloads say which item and key
  was clicked, but the click still opens the whole block: focusing the row
  itself is a follow-on.
