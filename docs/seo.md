# SEO analysis and drafting

Kiln's SEO support has two halves, and they are deliberately independent.
(A third, smaller piece — [per-type default patterns](#per-type-default-patterns)
— needs neither.)

| | Analysis | Drafting |
|---|---|---|
| What it does | Scores the page and lists fixable findings | Proposes a title, description and keywords |
| Configuration | None | Required (off by default) |
| Network | None | Whatever provider you point it at |
| Availability | Every install | Only when configured |

Drafting here proposes *metadata*. Writing help for the page **body** —
draft, summarize, rewrite a block — is a separate feature with its own switch;
see [AI block assist in the editor](ai-assist.md).

**The analysis is always on.** It needs no configuration, no model and no
network, and it is what most of the value lives in — the traffic light, the
length checks, the keyphrase and readability advice. If you never read past
this paragraph, the feature still works.

## Analysis

The panel lives in the content editor's **SEO & scheduling** section: a grade
in the header (`Good` / `Needs work` / `Poor`, driven by severity — advisory
notices never turn it amber) plus an "n of m checks passing" counter and a list
of findings. Nothing it reports ever blocks a save; findings are advice.

Checks cover meta title and description lengths, focus-keyphrase presence in
the title, slug, opening paragraph and description, keyphrase density, content
length, heading presence and level order, images missing alt text, the social
image, and readability. The heading checks judge the outline the page renders:
the page title is its H1, so a first heading at H3 or deeper, or an H1 in the
body, is a warning, and the titles of gallery, accordion, FAQ, how-to and
newsletter signup blocks count as H2s. The alt-text check includes each gallery
image and skips an image marked decorative in the media library, as the
publish gate does. The details are in
[Accessibility checks](advisories.md#accessibility-checks-495).

Two honest limitations:

- **Keyphrase and readability checks are English-only.** Word comparison runs
  through the same stop-word stripping the slug derivation uses, which is
  English, and the Flesch syllable heuristic is meaningless in other languages.
  For a non-English record those checks report "not applicable" rather than
  confidently wrong advice. Length and presence checks are language-neutral and
  always run.
- **Checks with nothing to judge stay neutral.** A brand-new empty draft shows
  no findings rather than a wall of red.

Implementation: `KilnCMS.Seo.Analyzer` (pure) over `Kiln.Advisory.Walk` (the
body walk). Findings carry codes and numbers, never prose — messages live in
`KilnCMSWeb.SeoComponents.finding_message/2`, so they translate.

## Bulk editing

The SEO panel works one document at a time. To fix many at once, open
**SEO bulk editor** in the console sidebar, with the other author screens
(select **Show all tools** first if your sidebar shows the essentials only),
or go to `/editor/seo`. It is a table of one content type's documents with the
SEO title, meta description, keywords and social image editable in place.

You need the editor or admin role; a viewer is turned away. An editor whose
role covers no content type on the site sees "You can't edit any content type
on this site."

1. Pick the **Content type**. Only the types you may author are offered.
2. Narrow it if you like: **Locale**, **Status**, and **Problem**, which lists
   the documents with a missing, too-short or too-long SEO title or
   description, no focus keyphrase, or no social image. The bounds are the
   analysis panel's own: 30–`title_max` characters for a title (60 by
   default), 70–`description_max` for a description (160).
3. Type into the cells. Each one shows its character count and the panel's
   findings for that field as you type.
4. Click **Save changes**. Each edited document is saved on its own, and its
   row says how it went.

Fifty documents a page; **Previous** and **Next** page through the rest.
Save or discard your edits before changing filters or pages.

**Keywords** is the whole `seo_keywords` list, comma-separated. The first entry
is the focus keyphrase, so put the phrase the page should rank for first.

### Saves are the editor's Save

Each row is saved exactly as **Save draft** in the content editor saves it:

- **A draft or in-review document** is updated directly.
- **A published document** keeps your edit in its
  [working copy](working-copy.md). Readers see nothing new until someone
  clicks **Publish changes**, in the document or
  [for many at once](working-copy.md#publish-the-changes-of-many-records-at-once)
  in the content list. The row says *Saved to
  the working copy* and gets the *edited since publishing* marker. The bulk
  editor never publishes, because Publish changes promotes the whole working
  copy, body included.

So everything a Save checks is checked for each row: your permissions on the
type, per-field grants, the version history, and conflicts. Open editors of
the document are told about the save, as they are about each other's.

### When a row isn't saved

- **Someone else changed the document** since the page loaded, saved it or
  changed its status. The row reloads with their version and keeps your edits
  on top, unsaved. Check them and click **Save changes** again, or click
  **Drop my edits**. Nothing is overwritten silently.
- **Validation errors** (an invalid social image URL, a value too long) are
  listed under the row's title. The other rows are saved regardless.
- **A cell you can't edit** is greyed out. That happens when your field
  grants leave the field out, when the document is a translation and the type
  shares the field across languages (edit it on the original), or when you
  can't edit the document at all (*Read-only for you*).

### If your temporary role ends while you are editing

The table stays open if it has unsaved edits and your own role may still edit
this content type. Your edits stay in the rows and fields you may still change;
the others go. A row someone saved meanwhile is marked as changed. Check the
rows that are left and click **Save changes**. If your own role can't edit the
type, the page closes and the unsaved edits are lost.

If you see *We can't check your access right now. Nothing is being saved until
we can, so keep this page open.*, wait until it has gone before you type or
save: what you type meanwhile is not taken in. See
[What happens to an open page when a temporary role ends](account-administration.md#what-happens-to-an-open-page-when-a-temporary-role-ends).

### Suggest with AI

When [drafting](#drafting-optional) is configured for the site, each row has
**Suggest with AI**. The proposal for the title, description and keywords
appears under the row. **Use suggestion** copies it into the cells as an
ordinary unsaved edit, and nothing is saved until you click **Save changes**.
Suggestions count against the same rate limits as the editor's. At most three
run on a page at once, and a row needs enough body text to draft from.

### Differences from the editor

- No change note is asked for, even on a type the Safety fields page lists
  as asking for one. Like an API write, the bulk editor saves without a note
  rather than refuse. Edits to a published document go to its working copy,
  and the note is asked for when someone publishes them from the editor.
- Changing the focus keyphrase of a draft does not re-derive its slug, as the
  editor does for an underived slug. Open the document to update the slug.
- The **Problem** filter counts characters as code points, while the panel
  counts what you see. For emoji or combining accents the two can disagree by
  a character or two near a bound.

## Per-type default patterns

Neither half above writes anything. If you want every record of a type to get a
consistent `<title>` without an author typing one, give the type a **pattern**:

```
Editor → Content types (/editor/types) → a type → Default SEO title
```

`[category]: [title]` is a typical one. Compiled types declare the same thing
in code:

```elixir
use KilnCMS.CMS.Content,
  type: :post,
  seo_title_pattern: "[category]: [title]",
  seo_description_pattern: "[excerpt]"
```

**Don't put `[site-name]` in a title pattern.** The layout already appends
` · <your site name>` to every page title, so `"[title] | [site-name]"` renders
`Sourdough basics | Acme · Acme`. The token exists for description patterns and
for the rare title that needs the name somewhere other than the end.

Tokens are the same bracket syntax the slug and path-alias patterns use, and
validated the same way — a typo like `[titel]` is rejected when you
save the type, not discovered in a search result:

| Token | Expands to |
|---|---|
| `[title]` | The record's title, as written |
| `[excerpt]` | The excerpt, on types that have one |
| `[category]` | The category's **name** (not its slug) |
| `[site-name]` | Your site name, from white-label branding |
| `[yyyy]` `[mm]` `[dd]` | Publish date, else scheduled date, else created |
| `[field:<name>]` | A custom field's value, as written: text or a number. A list field expands to nothing here |

Renaming a custom field in the console updates its token in a dynamic type's
patterns. In a compiled type's `use` line you change it yourself
([Patterns follow a rename](extending-content.md#patterns-follow-a-rename)).

Unlike a slug, nothing is slugified: this is prose, and the separators are
whatever you typed between the brackets. A token that expands to nothing takes
its neighbouring separator with it, so `[title] | [category]` on an
uncategorized record renders `Kiln guide`, not `Kiln guide | `.

**A pattern is a default, never an overwrite.** Three consequences worth
knowing:

- An author who types a title keeps it. The pattern only fills a field the
  record left blank.
- Nothing is written to the record — the expansion happens when the page is
  rendered, and the page's ETag covers the resolved values. So changing a
  type's pattern re-titles every record that never had one, immediately, with
  no backfill and nothing to re-publish.
- The editor's SEO panel scores what the record itself holds. A record relying
  on the pattern shows an empty title there and the length check says so, which
  is the honest reading: the pattern is the type's, not the record's. Type a
  title if you want it analyzed.

**Patterns reach every surface that renders a description.** The delivered
HTML page (`<title>`, meta description, Open Graph and Twitter tags, inline
JSON-LD), and also: RSS/Atom/JSON Feed summaries, the `.ics` `DESCRIPTION`, the
event index's `index.json`, `llms.txt`, auto-posted social text, the ActivityPub
`Note` summary, the fired `:json_ld` artifact, and the preview/webhook payload.
A document does not describe itself one way on its own page and another way in
the feed that links to it.

Surfaces that report a record's fields as **stored data** still report the
stored ones, and deliberately: the export (#487) and the version history. A
patterned title re-imported as an author-typed one would be a silent override.

The headless read APIs report both. `seo_title` / `seo_description` are the
columns — blank means nobody typed one — and `effective_seo_title` /
`effective_seo_description` are what a renderer should print. The
preview/webhook payload carries both for the same reason.

Implementation: `KilnCMS.Seo.Pattern` (the vocabulary), `KilnCMS.Seo.Patterns`
(resolution) and `KilnCMS.CMS.Calculations.EffectiveSeo` (the two calculations,
which carry their own tokens' data dependencies into any read that names them).

### On a paywall teaser, some tokens go quiet

A gated document's teaser is read through a pinned set of columns with no
relationships and no `custom_fields` — the same restriction that keeps the block
tree away from a teaser, and widening it for these two tokens would widen it for
every other consumer of that record too. So on a teaser (and on a passphrase
lock page) `[category]` and `[field:<name>]` expand to nothing, and the
separator beside them drops out with them. The teaser's title is shorter than
the full page's, never malformed.

The teaser's *visible* summary is unaffected either way: that stays the
author's own excerpt or description, never a pattern, because it is body copy
a locked-out reader reads rather than a meta tag.

### On a fired artifact, from the next publish

The `:json_ld` surface is a stored artifact, fired when a document is published,
and so is the `social` object on the `:json` surface
([Link previews](headless-consumer-guide.md#link-previews-the-social-object)).
Editing a type's pattern re-titles every *page* at once, but an artifact already
on disk keeps the values it was fired with until that document is published
again or re-fired (`mix kiln.refire_all`, or `KilnCMS.Firing.Sweep.run/0` on a
release). Stale, in other words, where it used to be permanently wrong.

## Drafting (optional)

Off by default. With `generator: nil` no module is called and nothing leaves
the deployment.

### On-prem (recommended)

Run a model next to Kiln and no content crosses the network boundary:

```bash
# Anything req_llm's `ollama` or `vllm` provider can reach.
SEO_MODEL=ollama:llama3.1
```

The environment variables are read in the production/release branch of
`config/runtime.exs`, alongside `MEILI_URL` and the rest — so for dev or test,
configure it in a config file instead:

```elixir
config :kiln_cms, KilnCMS.Seo,
  generator: KilnCMS.Seo.Generator.ReqLLM,
  model: "ollama:llama3.1"
```

Point `req_llm` at a non-default endpoint with its own provider configuration;
every provider's `base_url` is overridable, so an OpenAI-compatible local
server works without any Kiln code.

### A hosted provider

```bash
SEO_MODEL=anthropic:claude-sonnet-5
ANTHROPIC_API_KEY=...
```

**This sends content to a third party.** Specifically: the page title, its
excerpt, its headings, any existing SEO values, and the body text (truncated to
`max_input_chars`, keeping the opening and closing passages). Kiln announces
this at boot:

```
[warning] SEO drafting is enabled against anthropic (anthropic:claude-sonnet-5).
Page title, excerpt and body text are sent to that provider when an editor asks
for suggestions. Add it to your DPA's subprocessor list, or point SEO_MODEL at a
local endpoint (e.g. ollama:llama3.1) to keep content in the deployment.
```

The editor also shows a standing notice next to the suggest control, because
the operator made this choice and the editor clicking the button did not. If you
enable a hosted provider, add it to your DPA's subprocessor list — see
`docs/data-flows.md`.

**Kiln never reads or stores the operator's provider API keys.** `req_llm`
resolves them from its own configuration and environment, so no new secret
enters Kiln's config, database or release environment.

A site admin can instead give the site its own provider, key and model at
`/editor/site-ai`; that site then uses it and nothing of the operator's. See
[Per-site provider](ai-assist.md#per-site-provider).

### Settings

```elixir
config :kiln_cms, KilnCMS.Seo,
  generator: nil,             # nil ⇒ drafting off entirely
  model: nil,                 # "provider:model" spec for req_llm
  temperature: 0.3,
  max_tokens: 700,
  timeout_ms: 20_000,
  max_input_chars: 12_000,    # body budget; head + tail are kept. Enforced
                              # again after fence-neutralization, which can
                              # expand a rule-heavy body several-fold.
  min_words: 50,              # below this, drafting is refused as pointless
  title_max: 60,
  description_max: 160,
  keyword_max: 5,
  per_user_limit: {20, :timer.minutes(1)},
  per_org_limit: {200, :timer.hours(1)},
  unattended_share: 0.5       # of per_org_limit, for callers with nobody
                              # waiting on them (automation reactions)
```

Both rate-limit buckets must pass. The per-user bucket stops a stuck button or
a replayed event; the per-org bucket is the actual spend ceiling.

**Unattended callers stop early, so people keep a reserve.** The
`suggest_metadata` automation reaction ([`docs/automation.md`](automation.md))
draws on the same per-org budget as the editor's button, so a busy rule could
exhaust the hourly allowance and leave every editor with a rate-limit error
caused by something they cannot see. A caller marked unattended may only
proceed while the org has spent **less than `unattended_share` of its window** —
counting every caller's spend, not just automation's. At the defaults that
leaves at least 100 of the 200 available to a person at any moment in the hour.

Reading the shared counter is the point. A sub-bucket that counted only
unattended calls would still let a background rule take the last unit when
editors sat at 199 of 200 and automation had spent nothing — which is the
failure this exists to prevent. The consequence is that automation's room
shrinks as editors work, which is the intended priority.

`unattended_share: 0.0` keeps automation off this budget entirely, and reports
itself as `{:error, :unattended_disabled}` rather than as a rate limit an
operator would wait out. `1.0` restores the pre-#943 shared bucket. A value
that isn't a number between 0 and 1 — `50`, meaning percent, is the natural
mistake — fails closed to 0 and logs which key was wrong.

There is deliberately **no draft cache**: a draft is per-document,
per-revision and per-org, and a cache key loose enough to ever hit would be a
cross-tenant leak.

## What is guaranteed regardless of provider

- **Nothing is written without a human click.** Drafting proposes; an editor
  accepts each field. This is the primary control, and it holds even if a model
  is compromised or a prompt injection succeeds.
- **Output is constrained, not trusted.** Every draft goes through
  `KilnCMS.Seo.Draft.normalize/1`: collapsed to a single line, markup stripped,
  hard-truncated to the configured maxima, and any value still carrying a URL
  is dropped rather than offered. Drafted text lands in `<meta>` tags on your
  public site, so a smuggled link is exactly what an injection would be after.
- **The model gets no tools.** The generator callback takes strings and returns
  strings. It cannot call Ash actions, read other records, or reach the network
  beyond its own provider.
- **Drafts are generated in the record's locale**, not the admin UI's.

Everything the author controls — the title, the excerpt, the headings, the
existing SEO values and the body — is fenced and labeled as untrusted data in
the prompt, and passed through `KilnCMS.LLM.Fence` so that nothing inside a
region can close it early. The labeled fields and the body get *separate*
regions, so a body line reading `Current SEO title: …` cannot pass for the real
field. That helps and costs nothing, but it is not a security boundary — the
three points above are. `KilnCMS.LLM.Fence` is where that defence lives for all
three of Kiln's prompt builders; extend it there rather than per feature.

## Writing your own generator

`KilnCMS.Seo.Generator` is a behaviour; point config at any module implementing
it:

```elixir
defmodule MyApp.SeoGenerator do
  @behaviour KilnCMS.Seo.Generator

  @impl true
  def draft(document, _opts) do
    {:ok, %KilnCMS.Seo.Draft{seo_title: "…", seo_description: "…", seo_keywords: ["…"]}}
  end
end
```

`document` is a `KilnCMS.Seo.Document` — an explicit allow-list of content
fields, already truncated. Whatever you return is normalized before it reaches
the editor, so you cannot accidentally ship an over-long or markup-bearing
value.

## Troubleshooting

**The suggest control never appears.** Drafting is off. Both `generator:` and
`model:` must be set; check `KilnCMS.Seo.enabled?()`.

**Drafts fail against a local model.** Small models often lack the
tool-calling or JSON-schema support that provider-native structured output
needs. The adapter already falls back to asking for plain JSON and recovering
the object itself, so this usually still works — but a model that cannot follow
a formatting instruction at all will return `{:error, :unparsable}`. Try a
larger or more instruction-tuned model.

**`{:error, :too_short}`.** The body is under `min_words`. Generating metadata
for a near-empty page burns tokens to hallucinate, so it is refused before
reaching the provider.

**Spend.** Every generation emits `[:kiln_cms, :seo, :draft, :stop]` telemetry
carrying token usage, model, provider and outcome — see `docs/observability.md`.

## `security.txt`

Next to `robots.txt` and `sitemap.xml`, each site can serve
**`/.well-known/security.txt`** ([RFC 9116](https://www.rfc-editor.org/rfc/rfc9116)):
where a security researcher reports a vulnerability in that site.

```
Editor → Configure → Organization → Security contact (/editor/security-txt)
```

An admin sets one or more **contacts** (`mailto:`, `https://` or `tel:`,
preferred first) and an **expiry date**, both required by the RFC, plus
optionally a disclosure **policy** URL, **preferred languages**, an
**encryption** key (`https://` URL or `openpgp4fpr:` fingerprint) and an
**acknowledgments** page. `Canonical` is not a setting: it is the site's own
URL, derived from the request's host, so each tenant's file names its own host
and a site that moves to a custom domain follows at once.

- **Per site, no deployment default.** A contact is a promise that someone
  reads it, so the operator cannot make one on every tenant's behalf. A site
  with no contact answers **404**, which RFC 9116 reads as "no security.txt".
- **Expiry.** The page warns when the date has passed, is within 30 days, or
  is more than the RFC's recommended year away. A past date cannot be saved,
  but a saved one lapses; an expired file is still served (a stale contact
  beats none), and researchers are told to treat it as stale, so renew it.
- **One line per value.** The file is `Field: value` lines, so a line break in
  a value would forge a field. Values are held to one line of printable ASCII
  when saved and again when rendered.
- `/security.txt` redirects (301) to the `.well-known` path. The response is
  `text/plain; charset=utf-8`, rate-limited like `robots.txt` (`:probe`), and
  cached per site for five minutes server-side, busted on save.

Only admins can edit it (`KilnCMS.CMS.SiteSecurityTxt`); the file, and the row
behind it, are public.

## Robots: `noindex` and `nofollow`

Each document carries two flags, **noindex** and **nofollow** (#2256), both off
by default. They are sent as `<meta name="robots">` and an `x-robots-tag`
response header (one helper builds both, so they agree) when either is set.

`noindex` also removes the document from the discovery surfaces Kiln
generates, so the site does not advertise a page it asks crawlers to skip:

- `/sitemap.xml` and `/news-sitemap.xml`
- `/llms.txt`
- every feed: the site feed, per-type, category and tag feeds (Atom and JSON)

`nofollow` on its own changes nothing in those lists; a nofollow-only document
stays listed.

The flags are an instruction to crawlers, not a delivery switch. The document is
still served, and still appears in the sync/change feed, the fired artifacts,
the static export, JSON:API and GraphQL, each carrying the flags so a separate
frontend can honor them.

How fast a crawler may fetch pages is a separate setting: a search engine whose
address DNS has verified gets twice the browser rate limit by default, any other
claim at most the browser limit, and a site admin can lower it at
**Sign-in & access → Bot budgets**; see
[bot-budgets.md](bot-budgets.md#verified-search-engines).

The flags are part of the document's working copy: while a published document
has a pending working copy, changing them takes effect on the live page when
the working copy is published, like any other field.

In the editor, open the inspector's **Settings** tab: both flags are
checkboxes in the **SEO & scheduling** section beside the canonical URL,
**Hide from search engines** (`noindex`) and **Do not follow links**
(`nofollow`). Tick one and save; the next fetch of the published page carries
the tag (`curl -sI <url> | grep -i x-robots-tag`). They follow the same field grants and soft locks as the canonical URL: an
editor whose grant leaves them out cannot change them.

The SEO panel also carries an advisory warning, `noindex_nav_linked`, when a
published document is hidden from search but an enabled menu item links to it.
"Enabled" is the same test the structure view's "not in any menu" badge uses
(`KilnCMS.CMS.Menus.linked_content_ids/1`): the item is visible, and so is every
ancestor up to a root. It is a prompt to confirm, not a block; `nofollow` alone
never triggers it. The menu lookup is one read per editor session and document,
and is skipped for drafts.

### Per-type defaults

A content type can start its new documents with either flag on: the
`noindex_default` / `nofollow_default` options of `use KilnCMS.CMS.Content` for a
compiled type, or the two checkboxes on the type's page under **Content types**
for an admin-defined one (*New entries are hidden from search engines
(noindex)* and *New entries tell search engines not to follow links
(nofollow)*). A flag takes the default only when the create does not
name it, so an explicit `false` (or `true`) from an editor, the API or an import
always wins. Duplicates and translations copy the source document's flags and
ignore the default; an editor whose field grant leaves the flags out still gets
them copied, so a copy never makes a hidden page indexable. Defaults are not retroactive: documents that already exist
keep what they have, and changing a default touches only documents created
afterwards.

## `robots.txt`

Each site serves its own **`/robots.txt`** ([RFC 9309](https://www.rfc-editor.org/rfc/rfc9309)),
on its own host. Since #2469 a site admin can ask crawlers to stay out of
paths, and opt out of AI crawlers with one switch:

```
Editor → Configure → Outbound → robots.txt (/editor/robots-txt)
```

A site that has set nothing serves the file every site served before, every
crawler allowed, followed by the Sitemap lines:

```
User-agent: *
Allow: /

Sitemap: https://example.com/sitemap.xml
```

Three things robots.txt is not:

- **Not access control.** A crawler that follows RFC 9309 obeys the file; one
  that does not still gets every page. To refuse an address or range, use
  [Blocked addresses](ip-blocking.md). To limit what a crawler may cost the
  site, use [bot budgets](bot-budgets.md#lower-the-budgets-for-one-site).
- **Not `noindex`.** `Disallow` stops a crawler fetching a page, not a search
  engine listing its URL when other sites link to it. To keep a page out of
  results, use the `noindex` flag (above) and leave the page
  fetchable, so the crawler can read the tag.
- **Not the per-page robots flags.** Those (above) say what a crawler may do
  with a page once it has it; this file says which paths it should fetch at
  all.

### Opt out of AI crawlers

You need the admin role. An editor or viewer who opens the page is sent to the
access-denied page.

1. Open **robots.txt** under **Outbound** in the console sidebar, next to
   **IndexNow**, or go to `/editor/robots-txt`. The page opens with "Which
   crawlers may fetch which pages of this site." and ends with **As served**:
   the site's robots.txt URL and the file exactly as it is served now.
2. Under **AI crawlers**, tick **Block AI training**. The crawlers it names are
   listed under the switch.
3. To take the site out of AI search answers and assistant fetches as well,
   tick **Also block AI search and assistants**. This turns **Block AI
   training** on with it and greys it out; unticking the second switch later
   leaves the first one on.
4. Select **Save**. You see "robots.txt saved.", and **As served** starts with
   a group that names every blocked crawler on its own `User-agent:` line,
   followed by `Disallow: /`.

The tokens each switch disallows, as of this release:

| Switch | Disallows |
|---|---|
| **Block AI training** | `GPTBot`, `ClaudeBot`, `anthropic-ai`, `Google-Extended`, `Applebot-Extended`, `CCBot`, `meta-externalagent`, `Bytespider` |
| **Also block AI search and assistants** | everything above, plus `OAI-SearchBot`, `ChatGPT-User`, `Claude-SearchBot`, `Claude-User`, `PerplexityBot`, `Perplexity-User`, `meta-externalfetcher`, `DuckAssistBot`, `MistralAI-User` |

- **The lists follow the release.** They live in code
  (`KilnCMS.BotClass.ai_training_tokens/0` and `ai_agent_tokens/0`), not in
  the site's settings, so when a release learns a new AI crawler, every site
  with the switch on disallows it from the next request.
- **`Google-Extended` and `Applebot-Extended` do not block search.** They are
  robots.txt-only tokens: Google and Apple crawl with `Googlebot` and
  `Applebot` and read these to decide whether the pages may be used for AI.
  Blocking them leaves the site in Google and Apple search.
- **Some assistant fetchers may ignore the file.** OpenAI, Perplexity and Meta
  say their user-triggered fetchers (`ChatGPT-User`, `Perplexity-User`,
  `meta-externalfetcher`) may not follow robots.txt, because a person asked
  for the page. The page says so under the second switch.
- **Not every AI crawler is in a preset.** `Amazonbot` and
  `Google-CloudVertexBot` count as AI crawlers for bot budgets but are in
  neither switch. Add a rule for one if you want it out.
- **`/llms.txt` is unchanged.** It still lists the site's published pages for
  any client that asks; see [GEO](geo.md#keeping-ai-crawlers-out).

### Write rules for crawlers

You need the admin role.

1. On `/editor/robots-txt`, under **Your rules**, select **Add rule**. A box
   appears with **User agent**, **Allow (one path per line)** and **Disallow
   (one path per line)**.
2. In **User agent**, type the crawler's robots.txt name (its product token,
   such as `Googlebot` or `bingbot`), or `*` for every crawler that no other
   rule names.
3. Type paths, one per line, in **Allow** or **Disallow**. A rule needs at
   least one path.
4. Select **Save**. You see "robots.txt saved." and the rule appears under
   **As served**, and on `/robots.txt` from the next request.

To drop a rule, select the bin icon (**Remove this rule**) beside its user
agent, then **Save**. A box left completely empty is dropped when you save.

For example, with **Block AI training** ticked, a `Googlebot` rule that
disallows `/search`, and a `*` rule that disallows `/tmp/`, the site serves:

```
User-agent: GPTBot
User-agent: ClaudeBot
User-agent: anthropic-ai
User-agent: Google-Extended
User-agent: Applebot-Extended
User-agent: CCBot
User-agent: meta-externalagent
User-agent: Bytespider
Disallow: /

User-agent: Googlebot
Disallow: /search

User-agent: *
Disallow: /tmp/

Sitemap: https://example.com/sitemap.xml
```

Here Googlebot may fetch `/tmp/`: see the next section.

**User agents.** A product token is letters, digits, `.`, `_` and `-`, at most
64 bytes. Leave the version off: `GPTBot/1.0` is a user-agent header, not a
token, and is refused, because crawlers match the token alone. Names are
compared without case, and each crawler may have one rule: `googlebot` and
`Googlebot` together are refused, so put all of one crawler's paths in one
rule.

**Paths.**

- Each starts with `/` and is one line of printable ASCII, at most 200 bytes.
  Spaces are refused, and so is anything outside ASCII: percent-encode it
  (`/caf%C3%A9/`), which is how crawlers compare paths.
- `#` is refused. It starts a comment in robots.txt, so `Disallow: /a#b` is
  read as `Disallow: /a`, which blocks more than was written.
- `*` matches any run of characters, anywhere in the path: `/*.pdf`.
- `$` marks the end of the URL, and is allowed only as the last character:
  `/search$` disallows `/search` but not `/search/results`.
- When an `Allow` and a `Disallow` both match a URL, the longer path wins. A
  tie goes to `Allow`.
- There is no empty `Disallow:` (which means "allow everything"); write
  `Allow: /`. There is no `Crawl-delay` either: it is not in RFC 9309 and the
  major crawlers ignore it. Pacing is the job of
  [bot budgets](bot-budgets.md).

**Limits.** At most 50 rules (**Add rule** disappears at 50), and at most 20
`Allow` and 20 `Disallow` paths in one rule. At those limits the file stays
well under the 500 KiB that Google reads.

### Crawlers with their own rule skip the star rule

A crawler obeys the one group that names it, and only falls back to the
`User-agent: *` group when none does. So a crawler you give a rule of its own
ignores everything in the `*` rule. In the example above, Googlebot may fetch
`/tmp/`. If Googlebot must stay out of `/tmp/` as well, add `/tmp/` to its own
**Disallow** box. The page says this under **Your rules**.

The same holds for the crawlers in the AI presets: each is named in the preset
group, so a `*` rule never applies to them.

### The order of the file

`/robots.txt` is written in this order:

1. **The preset group.** One group naming every token of the switches that are
   on, with `Disallow: /`.
2. **Your rules**, in the order on the page, each with its `Allow` lines then
   its `Disallow` lines. A rule for a token that is also in a preset (compared
   without case) takes that token out of the preset group, and gets
   `Disallow: /` added to it, so the crawler is still named only once. A
   `GPTBot` rule that allows `/blog/` therefore serves
   `User-agent: GPTBot`, `Allow: /blog/`, `Disallow: /`: GPTBot may fetch
   `/blog/` and nothing else, because the longer path wins. A rule that allows
   `/` ties with the preset's `Disallow: /`, and the tie goes to `Allow`, so it
   lifts the preset for that one crawler.
3. **The `*` group**: your `*` rule wherever it sits in the list, or
   `Allow: /` if you have none. It is last because it is the fallback for
   every crawler not named above.
4. **The Sitemap lines**: `/sitemap.xml`, and `/news-sitemap.xml` once a
   content type publishes to Google News. They come from the site's own host,
   never from the settings.

Every value is checked again as the file is written, so a value that could
start a new line never reaches it, even from a row that was seeded or restored
without the checks.

### When a change reaches crawlers

- **Kiln serves it on the next request.** The rules are cached per site for
  five minutes, and a save or reset drops that cache on every node.
- **A CDN or proxy may keep the old file.** Kiln serves `/robots.txt` with
  Phoenix's default `cache-control: max-age=0, private, must-revalidate`, so a
  CDN that follows the origin's headers does not keep it. One set to cache
  regardless (a "cache everything" rule, an edge TTL override) keeps the old
  file until that time runs out: purge `/robots.txt` at the CDN after a
  change. If the CDN or proxy serves a robots.txt of its own (the way to block a
  crawler before this release), Kiln's never reaches crawlers: remove the
  CDN's rule, or keep editing it there.
- **Crawlers cache it too.** RFC 9309 lets a crawler keep a robots.txt for up
  to 24 hours, so a change can take that long to be obeyed.

### If the rules cannot be read

If the database cannot be read when a crawler asks, the site serves the
allow-all file above, with status `200` and `cache-control: no-store`, and logs
the failure. It never answers with a 5xx: Google and other crawlers read a
robots.txt that fails with a 5xx as "disallow everything", which would take the
site out of search over a passing outage. The next request after the database
recovers serves the site's rules again.

On `/editor/robots-txt`, the same failure shows "This site's robots.txt rules
could not be read. Reload the page and try again." and **Save** is refused with
that message, so a save cannot replace the stored rules with an empty form.

### Reset robots.txt

**Reset robots.txt** appears once the site has saved anything. Select it and
confirm "Remove every rule and preset? Every crawler will be allowed." You see
"robots.txt reset. Every crawler is allowed again." and the site serves the
allow-all file from the next request.

Every save and reset is recorded in the [security log](security-events.md) as
"Site setting changed", naming the setting, not the rules.

### What can go wrong

The save is refused, and nothing is saved, when a value breaks a rule. The
flash names the value, and the page keeps what you typed so you can fix it.

| What you see | What it means |
|---|---|
| Your rules: "/a#b" must be one line starting with /, in plain ASCII (percent-encode anything else), with no space or #. | A path does not start with `/`, holds a space, a `#` or a character outside ASCII, or puts `$` anywhere but last. |
| Your rules: "GPTBot/1.0" must be one robots.txt user-agent token (letters, digits, . _ -) or *. | The user agent has a version, a space or another character a token cannot hold. |
| Your rules: the rule for Googlebot needs at least one Allow or Disallow path. | The rule names a crawler but has no paths. Add one, or remove the rule. |
| Your rules: googlebot has more than one rule; put its paths in one. | Two rules name the same crawler, compared without case. |
| attribute user_agent is required | A rule has paths but no user agent. |
| Disallow: length must be less than or equal to 200. | A path in **Disallow** is longer than 200 bytes (**Allow:** for the other box). A user agent over 64 bytes, or a box with more than 20 paths, gets a length message of the same kind. |
| You don't have permission to change this site's robots.txt. | You are not an admin of this site, or lost the role since the page opened. |
| This site's robots.txt rules could not be read. Reload the page and try again. | The stored rules could not be read, so the page will not save over them. See [If the rules cannot be read](#if-the-rules-cannot-be-read). |
| robots.txt could not be saved. | Anything else went wrong saving; try again. |

**For developers.** The rules are `KilnCMS.CMS.SiteRobots`, one row per site
(`block_ai_training`, `block_ai_agents`, and `rules`, a list of
`KilnCMS.CMS.RobotsRule` with `user_agent`, `allow` and `disallow`), through
`KilnCMS.CMS.list_site_robots/1`, `save_site_robots/2` and
`reset_site_robots/2`. The row is world-readable, as the file is; writes are
admin-only. It is not on JSON:API, GraphQL or MCP. `KilnCMS.RobotsTxt.render/2`
builds the file, and `KilnCMSWeb.SitemapController.robots_txt/1` returns a
site's body as served, with `:ok` or `:unavailable` for whether its rules
could be read.

## IndexNow

[IndexNow](https://www.indexnow.org) lets a site tell search engines that a
URL changed, so they recrawl it now instead of whenever they next pass. One
submission to `api.indexnow.org` reaches every engine that takes part (Bing,
Yandex, Seznam, Naver, Yep and others); Google does not take part and keeps
reading `/sitemap.xml`.

```
Editor → Configure → Outbound → IndexNow (/editor/indexnow)
```

### Turn on IndexNow

You need the admin role on the site. An editor or viewer who opens the page is
sent to the access-denied page.

1. Open **IndexNow** under **Outbound** in the console sidebar, next to
   **robots.txt**, or go to `/editor/indexnow`. If the deployment does not
   submit (see [Which deployments submit](#which-deployments-submit)), a banner
   says "This deployment does not submit to IndexNow." You can still set the
   site up.
2. Tick **Submit this site's changed pages to IndexNow** and select **Save**.
   You see "IndexNow is on. Published pages will be submitted to search
   engines."
3. A **Key** section appears with the site's key and the address of its key
   file, `https://<your host>/indexnow.txt`. Open that link: it answers with
   the key as plain text. The engines fetch it to check that a submission
   naming your host came from you. Nothing else needs setting up.
4. Publish or update a public page. On a deployment that submits, about a
   minute later **Last submission** shows when it was sent, **Accepted** or
   **Failed**, and how many URLs went.

To stop, untick the box and select **Save**: you see "IndexNow is off.",
`/indexnow.txt` answers `404`, and anything still waiting is dropped unsent
by the next flush.

### What is submitted

A page's URL is queued when it is **published**, **edited while published**
(including publishing a working copy), **restored** from the trash or archive
straight onto the site, and when a live page is **unpublished**, **archived**
or **trashed**, so the engines learn it is gone. Scheduled publishes and
content releases count the same way. The URL is the one `/sitemap.xml` lists:
the page's path alias when it has one, under `/<locale>` for a non-default
locale. For a page taken down it is the address the page was live at, even when
a saved draft had moved it elsewhere.

These are never submitted:

- drafts and pages in review, and an archive or trash of a page that was never
  live;
- pages hidden from search engines (**noindex**, see above);
- members-only and passphrase-locked pages;
- pages whose canonical URL names a different page;
- a re-render of the whole site (a re-fire sweep), which changes no page's
  content.

### When it is sent

Not from the publish itself. Each URL waits in a per-site queue, where a page
saved ten times is one entry, and about a minute after the first change the
whole queue goes in one request (at most 10,000 URLs, the protocol's limit).
A content release of 500 pages is one request, not 500.

### Status and failures

The page shows the last submission: when, accepted or failed, how many URLs,
how many are still waiting, and the engine's answer when it refused.

- **429** (too many requests), a **5xx** or a network error: the URLs stay
  queued and the site backs off, for as long as the engine's `Retry-After`
  asks, else 5 minutes doubling with each failure in a row, at most a day. No
  request is sent for the site until then, however much is published. A sweep
  every 10 minutes sends what is waiting once the backoff has passed.
- **403** (the engine could not verify the key): the URLs stay queued and the
  site backs off, as above. Check that `https://<your host>/indexnow.txt`
  answers with the key shown on the page, and that nothing in front of Kiln
  blocks it or caches an old answer (Kiln sends it with `no-cache`).
- **400** and **422** (URLs not on the key's host) mean the same request can
  never succeed, so that batch is dropped, as it is for any other **4xx**. The
  page then says so under the error: "The search engine refused this batch, so
  its 12 URLs were dropped and won't be sent again. A page is queued again when
  it next changes." These URLs are not in the **Dropped** count, which is for
  the two cases below.
- URLs queued for a host the site no longer answers on (after a custom-domain
  change) are dropped and counted on the page.
- URLs still waiting after a week are dropped and counted on the page.

**Generate a new key** replaces the key and the file at once; the engines
check the new one on the next submission.

On the page itself:

| What you see | What it means |
|---|---|
| You don't have permission to change this site's IndexNow setting. | You are not an admin of this site, or lost the role since the page opened. |
| The IndexNow setting could not be saved. | Anything else went wrong saving; try again. |
| This deployment does not submit to IndexNow. | The site's setting is kept, but this deployment sends nothing. See the next section. |

`/indexnow.txt` answers `404` while the site has IndexNow off, and `503` with
`retry-after: 60` when the setting cannot be read, so an engine retries rather
than read the key as withdrawn.

### Which deployments submit

Only production. A deployment labelled with `KILN_ENV_LABEL` (staging,
preview) does not submit unless the operator sets `KILN_INDEXNOW=true`, and
`KILN_INDEXNOW=false` stops submission everywhere. A demo never submits. The
staging scrub deletes every site's IndexNow setting, so a production clone
cannot submit under production's key. See
[environment-variables.md](environment-variables.md#indexnow-2257).

### A separate frontend

IndexNow submits the URLs Kiln itself serves, under the site's own host. If
your public site is a separate frontend on another host (Astro, Next.js),
those are not the URLs your readers see: leave this off and submit from the
frontend's build, triggered by a [webhook](webhooks.md).

The key file lives at `/indexnow.txt` rather than `/<key>.txt`, and every
submission names it as its `keyLocation`. The protocol accepts both, and a
key file at the root vouches for every URL on the host.

## Link previews: Open Graph and X (Twitter) cards

When someone shares a link, the app they share it in (X, Slack, LinkedIn,
iMessage, Facebook) builds the preview card from tags in the page's `<head>`.
Every page Kiln renders carries two sets: Open Graph (`og:*`), which most apps
read, and the X (Twitter) Card (`twitter:*`), which X reads first (#164,
#2258). Both sets come from one resolution (`KilnCMSWeb.Layouts.social_meta/1`),
so the title, description and image in one always match the other.

| Tags | Value | Left out when |
|---|---|---|
| `og:title`, `twitter:title` | The page's **SEO title**, else its title. A type's [default pattern](#per-type-default-patterns) fills a blank SEO title. A page with no title of its own (the stock home page) gets the site name. | Never |
| `og:description`, `twitter:description` | The page's **SEO description**, or its type's pattern | There is no description |
| `og:image`, `twitter:image` | The page's **Social image**, else the site's **Default social image** (Branding) | Neither is set |
| `twitter:card` | `summary_large_image` when there is an image (the page's or the site's), else `summary` | Never |
| `twitter:site` | The site's **X (Twitter) username** (Branding), as `@handle` | The username is blank |

A tag with no value is left out rather than sent empty: no page carries
`content=""`, which some apps read as "this page has no title" instead of
falling back to the next tag. `og:type`, `og:url`, `og:locale` and
`og:locale:alternate` are unchanged. The same tags are on a gated post's
teaser and on a passphrase lock page, built from the teaser's fields.

**Images are always absolute, on the site's own host.** A Social image picked
from the media library is stored as a site-relative path (`/uploads/…`), and
a preview bot fetching the page cannot resolve that. Kiln prefixes the site's
own address: its custom domain if it has one, else its subdomain of
`TENANT_BASE_HOST`, else `PUBLIC_BASE_URL` for the default site. That applies to
the page's own image, the Default social image and the page's JSON-LD `image`
alike. A full
`https://` URL is used as typed. A relative image Kiln has no site to resolve
against is left out rather than put on the wrong host.

**There are no separate "social" override fields.** The SEO title, SEO
description and Social image in the editor's **SEO & scheduling** section are
the overrides: what a search result shows and what a link preview shows are the
same claim about the page, and a second set of fields would let them drift
apart with nothing to say which is current. To give a page a different preview
title, change its SEO title.

Two tags are not emitted yet: `twitter:creator` (the author's own account, which
needs a per-author handle) and `og:image:alt` / `twitter:image:alt` (the Social
image stores no alt text).

### Show your site's X account on link previews

`twitter:site` names the X account a card is credited to. It is set per site,
by a site admin; there is no environment variable or instance-wide default, so
one site's handle never appears on another site's pages.

1. In the console, open **Delivery → Branding** (`/editor/branding`). You need
   to be an admin of this site; editors and viewers can't open the page.
2. In the **Identity** section, find **X (Twitter) username**, below
   **Default social image**.
3. Type the account. Any of these work: `kilncms`, `@kilncms`, or the
   profile URL copied from the browser, such as `https://x.com/kilncms`,
   `https://twitter.com/kilncms/` or `https://x.com/kilncms?s=21`
   (`www.` and `mobile.` hosts are accepted too). A value Kiln can't use is
   flagged under the field as you type.
4. Click **Save branding**. The page reloads with "Branding saved." and the
   field shows the stored form, `@kilncms`.
5. Check a page. Fetch any public page and look for the tags:

   ```bash
   curl -s https://www.example.com/blog/hello-world | grep -E 'og:|twitter:'
   ```

   For a post with an SEO title, an SEO description and a Social image, on a
   site whose username is `@kilncms`:

   ```html
   <meta property="og:title" content="Hello, world">
   <meta property="og:description" content="Our first post.">
   <meta property="og:image" content="https://www.example.com/uploads/hello.png">
   <meta property="og:type" content="article">
   <meta property="og:locale" content="en">
   <meta property="og:url" content="https://www.example.com/blog/hello-world">
   <meta name="twitter:card" content="summary_large_image">
   <meta name="twitter:site" content="@kilncms">
   <meta name="twitter:title" content="Hello, world">
   <meta name="twitter:description" content="Our first post.">
   <meta name="twitter:image" content="https://www.example.com/uploads/hello.png">
   ```

   To see the card itself, paste the link into a new post on X (the preview
   appears in the composer) or into a Slack message. Apps cache previews,
   often for days, so a link shared before the change may keep its old card.

To remove the username, clear the field and save; **Reset to defaults**
clears it along with the rest of the branding.

A headless front end that renders its own pages reads the same username, the
Default social image and the site name from `GET /api/site`, so its cards match
these
([Add the site-level tags](headless-consumer-guide.md#add-the-site-level-tags)).

What can go wrong:

- **"must be an X (Twitter) username like @kilncms"**, under the field,
  and nothing is saved. The value is not 1 to 15 letters, digits or
  underscores (`@kiln-cms`, a 16-character name, a space), or it is a URL
  that isn't an X profile: another site, a post (`https://x.com/kilncms/status/1`),
  a link without `https://`, or one of X's own pages such as `home`,
  `explore`, `search`, `settings` or `i/…`. Those names are refused as bare
  handles too. Fix the value and save again; the rest of the form is kept.
  A refused logo, favicon, image or colour shows its message under its own
  field the same way.
- **A warning under the field: "This site's Code injection head HTML also
  adds a twitter:site tag".** A site that added the tag by hand under
  **Code injection** would now get it from Branding as well, and X reads
  whichever it likes. The warning shows while the username is set and the
  head HTML has a `twitter:site` meta tag. Follow its link to **Code
  injection**, delete that `<meta>` line from the head HTML and save there.
  The page still carries both tags until you do. The warning goes away
  the next time you open Branding.
- **No `twitter:site` on an error page.** Pages served before Kiln knows which
  site the request is for (some error pages) carry no site handle and no
  Default social image, rather than another site's.

## Google News sitemap

`/news-sitemap.xml` is the sitemap Google News reads beside `/sitemap.xml`.
Every `<url>` carries a `<news:news>` element with the publication name (the
site name from branding), the language (the record's locale as an ISO 639
code; `zh-cn` or `zh-tw` for Chinese), the publication date and the title.

A content type is included when its schema.org type is **`NewsArticle`**:
`schema_org_type: "NewsArticle"` on a compiled type, or the schema.org type
setting on a dynamic one. That is the whole opt-in, and `robots.txt` lists
the news sitemap once a type has it.

Google's limits apply: only articles published in the **last 48 hours**,
newest first, at most **1,000** URLs. Like the feeds, it lists only published
records whose audience is public. It is cached per site for five minutes and
dropped on every publish and unpublish, so a retracted article is gone on the
next request.

## Redirect a retired URL

A 301 from an old address keeps its search ranking and its inbound links
working. Kiln adds one by itself when you rename the slug of a **published**
record; this section is for the others, such as a page your old site served
under a different scheme. A redirect points at a **record**, not at a URL, so
it keeps landing on the record's current address however often it is renamed
again, and never makes a chain.

You need to be an **admin**.

1. In the console, open **Configure → Delivery → Redirects**
   (`/editor/redirects`). The **Redirects** tab lists every redirect with its
   current destination under **To (current)**.
2. Under **Add a manual redirect**, enter the old address in **From path**,
   starting with `/` (for example `/2019/05/old-post`), and pick its
   **Locale**.
3. Pick the **Target type** and enter the record's **Target slug**.
4. Click **Add redirect**. The flash says "Redirect from /2019/05/old-post
   created." and the row appears in the list. A draft target is accepted, with
   an **unpublished** badge; it starts redirecting once the draft is published.

To find addresses worth redirecting, open the **404s** tab: it lists the paths
visitors asked for that nothing served, most-requested first. **Create
redirect** on a row fills in **From path** and **Locale** for you; you still
choose the target. Once the redirect exists, the path leaves the 404 list.

To remove one, click the trash icon on its row and confirm "Delete this
redirect? The old URL will 404." An editor who may edit the target record can
also delete its redirects from the content editor, under **Redirects to this
address**.

To add many at once, for example after a migration, import a CSV file (below)
or use the API: `POST /api/json/redirects` or the GraphQL `createRedirect`
mutation, with an admin's `:read_write` key
([json-api.md → Managing redirects](json-api.md#managing-redirects)).

### Export and import redirects as CSV

The **Import and export** panel on the **Redirects** tab moves redirects in
and out as a spreadsheet. You need to be an **admin**, for both directions.

The file has these four columns. The header row must name all of them, in any
order:

```csv
path,locale,target_type,target_slug
/2019/05/old-post,en,post,new-post
/about-us,en,page,about
```

- `path` is the old address, starting with `/`.
- `locale` is the locale the old address was served in. Left empty, it is the
  site's default locale.
- `target_type` is the content type's name (`page`, `post`, or one of your own
  types), and `target_slug` the slug of the record to send visitors to. The
  record is looked up by that slug **in the row's locale**, in any state: a
  draft is accepted and starts redirecting once it is published. The file
  names records by slug, not by id, so a file exported from staging imports
  into production.

To export, click **Export CSV**. The download lists every redirect of the
site, the ones Kiln added when a slug was renamed as well as the manual ones,
sorted by path. One file holds at most 100,000 redirects; past that the
download is refused rather than cut short. A redirect whose target record no
longer exists is listed with an empty `target_slug`, which an import of that
file reports as refused.
A redirect added over the API whose target is in another locale than the
redirect itself is refused on import too, because the import looks the slug
up in the row's locale. Either way the existing redirect stays as it is.

To import:

1. Under **Redirects file**, choose a `.csv` file of at most 1 MB and 2,000
   rows. Split a larger list into several files.
2. Click **Preview import**. Nothing is written yet. The preview counts the
   rows that are **New**, would **Repoint** an existing redirect, are
   **Unchanged**, or are **Refused**, and lists the new, repointed and
   refused rows, refused ones first, each with its row number (the header is
   row 1, as in a spreadsheet) and, for a refused row, the reason. It shows
   the first 200 and says how many more there are; the counts cover them all.
3. Click **Import N redirects** to write them, or **Cancel**. The rows are
   checked again against the site as it is at that moment, then written one by
   one. Refused rows are skipped and the others are written; the flash says
   "Import finished: 12 added, 3 repointed, 1 refused." and the **Last import**
   list keeps the refused rows' reasons on screen.

An import only adds or repoints. A row whose path and locale already redirect
replaces that redirect's target, the same as **Add redirect** and the API.
Nothing is deleted: a redirect the file doesn't list stays. Paths that the
import makes work leave the **404s** list.

A cell that starts with `=`, `+`, `-` or `@` is written with a leading `'` in
the export, so a spreadsheet application never runs it as a formula; the
import removes that `'` again. Exporting and importing records no security
event: redirects are public, served to anyone who requests the old URL.

Problems with a whole file stop it before any row is looked at: "The first row
must name the columns path, locale, target_type, target_slug." (the header is
missing or misspelled), "The file is not UTF-8 text." (save it as **CSV
UTF-8**), "The file is not valid CSV: a quoted cell is never closed." (a cut-off
or hand-edited file), and "The file has more than 2000 redirects. Split it into
smaller files." A refused row gives one of these reasons, besides the path problems listed under *What
can go wrong* below:

- **"Expected 4 cells, found 3."**: the row has a missing or extra comma.
- **"“fr” is not a locale of this site."**: the locale isn't one the site
  serves.
- **"“recipe” is not a content type of this site."**
- **"No post with the slug “new-post” in locale en."**: check the slug and
  the locale. The record must belong to this site.
- **"The target slug is empty."**: often a row Kiln exported for a redirect
  whose record is gone. Name another record, or delete the row.
- **"Same path and locale as row 4."**: the file lists that redirect twice.
  The first row is used.
- **"You don't have permission to add redirects."**: your account stopped
  being an admin after you opened the page.

### What redirects do today

For reference, what Kiln's redirects cover, and what they don't yet:

- **Automatic redirects on rename.** Changing the address of a published record
  (its slug, or a `path_alias` added, changed or removed) adds a redirect from
  the old address. Changing an unpublished record adds none: nothing public
  lived there.
- **Redirects follow the record.** A redirect stores the record, not a
  destination URL, and delivery looks up the record's current address on each
  request (its `path_alias` when it has one). Renaming a record again never
  produces a chain of redirects, and a redirect at an unpublished or deleted
  record stops answering: the old address returns 404. The **Redirects** tab
  badges those rows **unpublished** or **target missing** so you can prune
  them.
- **One redirect per path and locale.** Writing a second one for the same
  path, by any route, replaces the first.
- **Where they are managed.** The **Redirects** tab, CSV import and export,
  the content editor (an editor who may edit a record can delete the redirects
  to it), the JSON:API (`/api/json/redirects`) and GraphQL. Static-site
  builders can read the list from the JSON:API; a live frontend asks
  `GET /api/resolve`.
- **The 404 list** (the **404s** tab) counts the addresses nothing on the site
  could serve, most-requested first, with a **Create redirect** shortcut on
  each row. It stores the path, the locale and the counts only, never an IP
  address or user agent. Rows are dropped after a retention period, the list
  is capped per site, and paths that look like vulnerability probing are left
  out.
- **The 404 list and scanner blocking share one funnel.** The same delivery
  404 that is counted on the **404s** tab also feeds scanner blocking
  ([`KILN_SCANNER_BLOCKING`](ip-blocking.md), off by default), and only
  after the redirect table has missed, so an address with a redirect is never
  counted by either.

Not available yet:

- **Hit counts.** A redirect doesn't record how often it is used or when it
  was last hit, so you can't yet tell which ones are safe to delete.
- **Pattern redirects.** Every redirect matches one exact path. A rule for a
  whole old section (`/2019/*`) or a regular expression isn't supported; list
  each address, for example with a CSV import.
- **Redirects to a URL.** A redirect always lands on a record of this site,
  never on an arbitrary path or another domain.

What can go wrong:

- **"The path must start with /."** or **"Enter a path starting with /."**:
  the path doesn't start with `/`, or is the site root, which can't redirect.
- **"No post with that slug and locale exists — check the target."** (with
  the type you picked): no record of that type has that slug in the chosen
  locale. Drafts count, so check the spelling and the locale.
- **"must be a path only, without a query string or fragment"**: drop the
  `?…` or `#…` part. A redirect matches the path alone.
- **"That path is already the target's own URL."**: the redirect would point
  at itself.
- **"You don't have permission to add redirects."**: your account stopped
  being an admin after you opened the page.
- **The old URL still shows a page.** Content beats redirects: if a published
  record now lives at that path, it is served and the redirect is ignored.
