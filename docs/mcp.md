# MCP endpoint — LLM authoring

KilnCMS serves a [Model Context Protocol](https://modelcontextprotocol.io)
(MCP) endpoint at **`/mcp`** so LLM clients (Claude Code, Claude Desktop,
custom agents) can read and **author** content with typed tools instead of
hand-rolled HTTP. It is powered by [`ash_ai`](https://hexdocs.pm/ash_ai): each
tool is an Ash action on the `KilnCMS.CMS` domain, executed as the caller
through the exact same policies as every other surface.

`/mcp` was historically the *only* key-authenticated surface that could write.
As of #330 the JSON:API and GraphQL surfaces are **also write-capable** (the
deliberate reversal of decision D7), using the **same** `:read_write` API-key
scope and resource policies described here — see
[json-api.md](json-api.md) → "Writing" and
[headless-graphql-api.md](headless-graphql-api.md) → "Mutations". `/mcp` remains
the LLM-tailored surface (typed tools, tool-list scoping) and, unlike those two,
exposes **no** publish/unpublish/delete tools at all — LLM authoring stays
draft-only by design.

## Authentication: write-scoped API keys

`/mcp` accepts **API keys only** (`Authorization: Bearer kiln_…`) — no JWT or
anonymous access; anything else, a valid, expired or garbled JWT included, is a
`401`. The scheme is case-insensitive, and the key need not be the first
`Authorization` value (a proxy may add its own); if there is more than one key,
the first decides (`KilnCMSWeb.Plugs.RequireApiKey`, #2632). Mint keys at `/editor/api-keys` (admin-only). A key acts as its owning
user, bounded by its `access` scope. A site's
[two-step sign-in requirement](two-factor-auth.md#requiring-two-step-sign-in-on-a-site)
never applies to a key: it keeps working for an owner the site holds.
A key [bound to its own networks](api.md#api-keys-third-party-access) is
answered with the same `401` from any other address (#2494), so mint an LLM
client's key with the networks of the machine it runs on when you know them.

| Key `access`  | Owner role | What the LLM can do over `/mcp`                          |
| ------------- | ---------- | -------------------------------------------------------- |
| Read-only     | any        | Read tools only (scoped to the owner's visibility)       |
| Read + write  | `:viewer`  | Reads only — the role has no authoring rights            |
| Read + write  | `:editor`  | Author: create/update drafts, stage edits to live records, create tags and categories, submit for review |
| Read + write  | `:admin`   | As editor, plus edit any record its role could           |
| Read + write with **Live writes** | `:editor` or `:admin` | As above, plus `update_tag`, `update_category`, `create_content_link` and `update_content_link` |
| Draft write   | `:viewer` service account | `create_*`; `update_*` of its **own drafts** only. No submit-for-review, no tags or categories, no publishing |

A `draft_write` key (#2273) is for a headless app that submits content, not for
an LLM author: it is refused on everything but creating drafts and editing the
ones it authored, and that bound holds even if its owner is later promoted. The
review, tag and category tools are not even listed for it. See the
[consumer guide](headless-consumer-guide.md#submitting-drafts-from-your-app-the-draft_write-key).
Over `/mcp` the `X-Kiln-On-Behalf-Of` header is not read, so a draft records the
key but no `on_behalf_of` label; use JSON:API or GraphQL when you need one.

**The recommended setup for an LLM author is a read + write key on a dedicated
`:editor` account**, without Live writes unless its client needs the four
tools above. Its work lands as drafts and goes through `in_review`;
publishing stays a human (admin) approval step. Publishing and hard deletes are
**never** exposed as tools, whatever the key or role, and the content policies
additionally forbid destroys for any API-key actor.

Enforcement is layered, all before the admin policy bypass:

1. **Transport** — `/mcp` requires a valid, unexpired, unrevoked key.
2. **Tool listing** — `tools/list` only offers tools the authenticated key may
   actually run, so a read key never even sees `create_page`.
3. **Policies** — every content/taxonomy/media resource forbids create/update
   for read-scoped keys (`KilnCMS.Accounts.Checks.ApiKeyWithoutWriteAccess`,
   which fails closed) and destroy for all keys, then the owner's role applies
   as usual. Taxonomy `update` and payload-link `create_link` / `update_link`
   also forbid an `/mcp` call from a key without
   [Live writes](#live-writes) (`KilnCMS.Accounts.Checks.McpKeyWithoutLiveWrites`).
4. **Validations** — over `/mcp`, the content `create_*` and `update_*`
   tools never set a publish date, and `update_*` never edits a record that is live or
   scheduled to go live (`KilnCMS.CMS.Validations.McpDraftOnly`; see
   [Live records](#live-records)). A validation, so it holds for every key
   and role.

### Live writes

A few tools change the public site the moment they run, with no draft and no
review: `update_tag` and `update_category` rename a term every published page
shows, and `create_content_link` and `update_content_link` write payload
links, which are public on a published source at once and go live with a
draft when it is published. `/mcp` offers these four only to a read + write
key minted with the **Live writes** capability. That holds whoever owns the
key, admins included: the rule sits above the rule that admits site admins to
everything (`KilnCMS.Accounts.Checks.McpKeyWithoutLiveWrites`).

- A key without it is not offered the four tools in `tools/list`, and a
  `tools/call` naming one is answered with the JSON-RPC error
  `Tool not found: <tool name>`. Nothing is written.
- Live writes is chosen when the key is minted and never changes after. To
  give an existing key's client these tools, mint a new key with it and
  revoke the old one. Only a read + write key can carry it.
- The capability is MCP's only. JSON:API and GraphQL keep their own rules:
  there a read + write key writes tags, categories and links as its owner's
  role allows, with or without Live writes.
- Every write an API key makes to a tag, category, tag group or payload link
  is recorded in the site's [security log](security-events.md) as
  `api_key_live_write`, on every surface, whether or not the key has Live
  writes.

`create_tag` and `create_category` are not gated: a new term changes no page
that is already published. They are recorded in the security log too.

### Mint a key that can make live writes

You need an admin account on the site. The key acts as the account you pick,
so it is usually a dedicated `:editor` account for the model.

1. Open **Operations → API keys** (`/editor/api-keys`). The form is under
   **Create a key**.
2. Fill in **Name**, **Acts as** and **Expires in** as for any key.
3. Under **Access**, choose **Read + write (MCP authoring)**. A checkbox
   appears below it: **Live writes over MCP (rename tags and categories, link
   from published pages)**, with a warning that these changes reach readers
   at once. The checkbox is shown only for Read + write.
4. Tick it and click **Create key**. The plaintext key is shown once; copy it
   into the client's configuration.
5. The new key's row in the list shows a **Live writes** badge beside its
   scope.

Check it from the client: `tools/list` (see
[Connecting a client](#connecting-a-client)) now includes `update_tag`,
`update_category`, `create_content_link` and `update_content_link`.

In Elixir, pass `live_writes: true` when minting:

```elixir
KilnCMS.Accounts.mint_api_key!(
  owner.id,
  "llm-author",
  DateTime.add(DateTime.utc_now(), 30, :day),
  %{access: :read_write, live_writes: true},
  actor: admin
)
```

What can go wrong:

- **The four tools are still missing from `tools/list`.** The key has no
  Live writes (check its row for the badge), its owner is not an editor or
  admin of the site, or the project overrides `:mcp_tools` without the four
  names.
- **`only a read + write key can make live writes`** on a mint: the call
  asked for `live_writes: true` with another `access`. The console never
  sends it for another scope; a ticked box left behind after switching the
  scope away from Read + write grants nothing.
- **The security posture page names the key** under **API keys**. That is
  expected: it lists every key with Live writes so an admin can check each
  one is still needed ([security-posture.md](security-posture.md#api-keys)).

## Tools

Reads (all policy-scoped — drafts are visible only if the owner is an editor):
`read_pages`, `read_posts`, `read_entries`, `read_type_definitions`,
`read_field_definitions`, `read_tags`, `read_tag_groups`, `read_categories`,
`read_menus`, `read_redirects`, `read_media`, `search_media`, and
`read_page_versions`, `read_post_versions` and `read_entry_versions`. The last
seven are described under [Menus and redirects](#menus-and-redirects),
[The media library](#the-media-library) and [Version history](#version-history).

> **Custom fields: `custom_filter`, `custom_where`, `custom_sort`.**
> `read_pages`, `read_posts` and `read_entries` take these under `input`.
> They're JSON:API's parameters as JSON, snake_case throughout. The tool's own
> `filter` and `sort` reach built-in columns only: a custom field's name in
> `filter` is a `no such field` error (or, if it matches a built-in column
> such as `title`, filters that column).
>
> ```json
> {"name": "read_posts", "arguments": {"input": {
>   "custom_filter": {"price": {"gt": 10}, "color": "red"},
>   "custom_sort": "-price,_native:title"}}}
> ```
>
> ```json
> {"name": "read_posts", "arguments": {"input": {
>   "custom_where": [
>     {"name": "price", "int": {"gte": 10, "lt": 50}},
>     {"name": "color", "string": {"in": ["red", "green"]}}]}}}
> ```
>
> - `custom_filter` maps field names to a value (equality) or to an object of
>   operators, and takes the `_or`, `_and` and `_not` groups and `_native` (built-in
>   columns). The
>   operators, value shapes, equality matching and private fields are in
>   [json-api.md](json-api.md) → "Custom fields".
> - `custom_where` is a list of typed conditions, `{"name": …, <kind>:
>   {operators}}` with exactly one kind, or a group (`_or` / `_and` of a list of
>   conditions, `_not` of one), nesting 4 deep and 50 conditions in all. See
>   [Typed conditions](json-api.md#typed-conditions-custom_where). It takes at
>   most 10 conditions at the top of the list (a group counts as one), and 50
>   values in an `in`:
>
>   ```json
>   {"name": "read_posts", "arguments": {"input": {
>     "custom_where": [
>       {"name": "price", "float": {"lt": 50}},
>       {"_or": [
>         {"name": "count", "int": {"eq": 1}},
>         {"_not": {"name": "count", "int": {"eq": 5}}}]}]}}}
>   ```
>
> - `custom_sort` sorts a single-valued reference or media field by its
>   target's current title (filename for media), with targets the key's owner
>   cannot read last; a list of them is refused. See "Sorting" in
>   [json-api.md](json-api.md) → "Custom fields".
> - A bad name, kind, operator or operand comes back with `isError: true` and
>   the API's error text, prefixed by the argument (`custom_where: unknown
>   operator "notEq" for an int condition …`). The text spells keys, kinds and
>   operators in snake_case (`custom_filter`, `date_time`, `not_eq`,
>   `is_null`), as these tools take them.

Search: `search_content` (`query`, optional `limit` 1–25 and `locale`) runs the
same hybrid search as `/api/search` and `/api/ask` — keyword, title, alias and
semantic legs fused and ranked, with the site's search synonyms applied
(`/editor/search-synonyms`) — under the key's own read policies, so an
editor's key finds drafts too. It answers one list across every content type,
best first, each hit with its `type`, `id`, `slug`, `score` and `legs`, plus
`also_searched`: the alternate wordings the site's synonyms added.

Authoring (require a write key + editor role): `create_page` / `update_page` /
`save_page_working_copy` / `submit_page_for_review`, the same four for posts
and dynamic-type entries (`create_entry` needs a `type_definition_id` —
discover them with `read_type_definitions`), plus `create_tag` and
`create_category`. `create_tag` takes an optional `tag_group_id` — discover
the groups with `read_tag_groups`. `update_tag` and `update_category` change an
existing tag or category, and go live at once; they are offered only to a key
with [Live writes](#live-writes) (see
[Tags and categories](#tags-and-categories)).

### Live records

MCP writes never put content in front of readers by themselves. Whatever the
key's role:

- **No tool sets a publish date.** `create_page`, `create_post` and
  `create_entry` refuse a `scheduled_at`, and `update_page`, `update_post`
  and `update_entry` refuse one that sets, moves or clears it. A scheduled record
  goes live with no one publishing it, so a person schedules it, in the
  editor or over JSON:API or GraphQL.
- **`update_*` edits drafts that are not set to go live** (and records in
  review or archived). It is refused on a record that is:
  - **published**, with an error naming `save_*_working_copy`: `update_*`
    writes the live row, so the edit would reach readers without anyone
    reviewing it;
  - **scheduled**, with a `scheduled_at` set;
  - **pending in a content release that is scheduled or publishing.** A
    release still open, or one that failed, does not count: a person opens
    it again before it goes live.

  A scheduled or release-held draft has no working copy, so a person takes
  it off the schedule or out of the release before a model can edit it.

`save_page_working_copy` / `save_post_working_copy` /
`save_entry_working_copy` edit a published record the way the editor does
([The working copy](working-copy.md)). The edit is held in the record's
working copy, readers keep the published version, and the document shows
**Live · draft** until a person clicks **Publish changes** (or discards the
changes). They take:

- `title` and the body as `block_tree` or `body_markdown` (not both) — the
  held text. Leave one out and the copy keeps what it had (the published text
  if there was no copy yet).
- `fields` — the other held settings, keyed as `update_*` takes them: `slug`,
  `path_alias`, `locale`, `excerpt`, the `seo_*` fields, `canonical_url`,
  `noindex`, `nofollow`, `custom_fields`, `category_id`, `featured_image_id`,
  and the tag and related-content ids (`tag_ids`, `add_tag_ids`,
  `remove_tag_ids`, and the same three for each related type). They are
  validated as an `update_*` would validate them. A key left out keeps what
  the copy holds. Any other key, such as the audience, passphrase or
  schedule, is refused with an error naming it: those are not held (they
  apply at once in the editor), so over `/mcp` they can be changed on a draft
  but not on a published record.

The working-copy tools refuse a record that is not published; use `update_*`
for those. A `draft_write` key gets neither the tools nor the action.

### When the record changes during a call

A tool reads the record and then writes it. If someone saves it or moves it to
another workflow state in between, `update_*` and `save_*_working_copy` are
refused, and so is `submit_*_for_review` when the state changed. The tool answers
`isError: true` with (#4070):

```text
This content was changed by someone else while the request was running, so
nothing was written. Read it again and retry.
```

The record is still there: read it again, check that the edit still makes
sense, and call the tool again. Don't create a new one. Pages, posts and
entries answer alike.

A `submit_*_for_review` that meets a mere save goes through: the draft enters
review with the text that was just saved. Send `expected_lock_version` to have
it refused.

The other refusals to tell it from (a tool may put `0: ` before their text, except
`could not be found`):

| The answer | What it means |
|------------|---------------|
| `could not be found` | No record this key can read has that id. A record that was trashed or deleted, one in another site, and one the key may not read (or may no longer read) all answer this, so the answer never says that such a record exists. |
| `this content was changed since you read it — it is now version 4 (draft); re-read it and retry` | The `expected_lock_version` you sent is not the record's version. |
| `This content is in the "published" state, so the submit_for_review action … does not apply` | `submit_*_for_review` on a record that is not a draft. |
| `0.custom_fields: the custom fields of this content type were being changed while the request was running …` | Someone renamed, reshaped or deleted a field while the call set its first value. Read the type's fields again (`read_field_definitions`) and retry. |
| `this record is not published, so it has no working copy to hold the change; use the update_* tool to edit it` | `save_*_working_copy` on a record that is not published. |

A race is caught only within one call. To be refused when the record changed
since you *read* it, a minute ago, say, send `expected_lock_version` with the
`lock_version` you read. `update_*` and `submit_*_for_review` take it under
`input`; `save_*_working_copy` does not.

The other write tools never give the conflict answer, because they have no race
to lose. `update_tag`, `update_category` and `update_content_link` look for the
row by its id alone, so the last write wins, and `could not be found` means
that the row is gone. A `create_*` tool writes a new row. One that
sets a custom field someone is changing at that moment is refused, with an error
on `custom_fields` that says to save again.

### Edit a published page from an MCP client

You need a read + write key on an `:editor` or `:admin` account (see the
table above), and a published page. A person with an editor or admin account
reviews the edit afterwards.

1. **Find the page and its id.** Call `read_pages` filtered on the slug:

   ```json
   {"name": "read_pages", "arguments": {"input": {},
     "filter": {"slug": {"eq": "about"}}}}
   ```

   The result lists the page with its `id`. Its `state` is `published`.

2. **Stage the edit.** Call `save_page_working_copy` with the page's id. Send
   only what changes:

   ```json
   {"name": "save_page_working_copy", "arguments": {"id": "<page id>",
     "input": {
       "title": "About the kitchen",
       "body_markdown": "We cook **seasonal** food.",
       "fields": {"seo_description": "Who we are and what we cook"}}}}
   ```

   The result is not `isError`. Readers still get the published title, body
   and description.

3. **Review and publish it.** In the editor, open the page from the content
   list (it is marked *edited since publishing*, and the **Unpublished
   changes** view lists every such page) or at
   `/editor/content/page/<page id>`. Its state pill reads **Live · draft**.
   Read the changes, then click **Publish changes**, or choose **Discard the
   changes** from the menu beside it. *Publish changes* needs an editor or
   admin account; it is not a tool, so the model cannot do this step.

Posts and entries work the same way with `read_posts` /
`save_post_working_copy` and `read_entries` / `save_entry_working_copy`.

What can go wrong:

- **`update_page` on the published page** answers `isError: true` with
  `this record is published, and MCP edits never go live directly; use the
  save_*_working_copy tool to stage the change for a person to publish`.
  Nothing is written. Use `save_page_working_copy`.
- **`update_page` on a page with a publish date, or in a scheduled release**,
  answers `isError: true` with `this record is scheduled to go live (a
  publish date or a scheduled release), and MCP edits never reach readers
  without a person publishing them; ask a person to take it off the schedule
  first`. Nothing is written.
- **`scheduled_at` in the input** of a `create_*` or `update_*` answers
  `isError: true` with `MCP writes cannot set a publish date (scheduled_at):
  a scheduled record goes live with no one publishing it. Leave it unset and
  ask a person to schedule it`. Nothing is written.
- **`save_page_working_copy` on a page that is not published** (a draft, a
  page in review, an archived one) answers `isError: true` with `this record
  is not published, so it has no working copy to hold the change; use the
  update_* tool to edit it`. Nothing is held. Use `update_page`.
- **Someone changed the page during the call.** The answer says so and nothing
  is written; read the page again and retry
  ([When the record changes during a call](#when-the-record-changes-during-a-call)).
- **Both `block_tree` and `body_markdown`** in one call is refused.
- **A key in `fields` that the copy doesn't hold** is refused with
  `holds only content fields; save <keys> through :update`.
- **A malformed Portable Text body in `block_tree`** is refused with its path,
  as on `update_*` (see *Body* below).
- **The tool isn't listed** for a read-only key, a `draft_write` key, or a
  write key on a `:viewer` account. On a project that overrides
  `:mcp_tools`, check the three names are in the list (see the end of this
  section).

This rule is MCP's. JSON:API `PATCH`, GraphQL and in-context editing still
edit a live record directly through `:update`, on purpose
([The working copy](working-copy.md#not-in-this-change)). A **content link**
on a published source also shows at once (see *Links* below).

Links: `read_content_links`, `create_content_link` and `update_content_link`
read and write payload links between any two records, the same links
`/api/json/content-links` writes ([json-api.md](json-api.md)). A link has a
`kind` naming the relation and an optional `position`, `label` and
`metadata`. Writing one is authorized as an edit of its **source** record, so
an editor key may link from anything it may update. Filter
`read_content_links` on `source_id` to see what a record already links to
before adding more. A link is not part of its source's document, so one on a
published record shows at once, with no version and no review, and one on a
draft goes live when the draft is published. That is why the two write tools
take a key with [Live writes](#live-writes). Three limits:

- `kind: reference` is refused. Those edges mirror a reference custom field;
  write the field instead.
- `kind` takes a name the server already knows (`related`, the default, and
  the kinds Kiln uses); an unknown name is refused rather than created, as on
  JSON:API ([json-api.md](json-api.md)). The tool's own description suggests
  `see_also`, which a server does not know unless something in it uses that
  kind.
- There is no delete tool, as for every other resource here. A link created
  in error is removed by a person, not by the model.

A read key is offered `read_content_links` only; the two write tools are
listed for a read + write key with [Live writes](#live-writes) whose owner is
an editor or admin of the site, so a write key without Live writes, a
viewer's write key and a `draft_write` key can't write links over `/mcp`. A key whose
owner is an editor or admin reads every link on the site; any other key reads
a link only when it may read both of its ends. For such a key a page holds, and
counts, only links it may read. If too few of the first 2,000 matching links are
readable to fill the page, the call is refused with "matches too many links to
page through: narrow it, by source_id or target_id". `update_content_link` changes
`position`, `label` and `metadata`: a link's ends and its `kind` are fixed,
so to point somewhere else, create a new link.

To link a post to background reading, check what it already links to, add
the link, then relabel it:

```json
{"name": "read_content_links", "arguments": {
  "filter": {"field": "source_id", "operator": "eq", "value": "<post id>"}}}
```

```json
{"name": "create_content_link", "arguments": {"input": {
  "source_id": "<post id>", "target_id": "<other record id>",
  "kind": "related", "position": 2, "label": "Background"}}}
```

The created link comes back as the tool result's text, a JSON object with
its `id`. Pass that id to change the link:

```json
{"name": "update_content_link", "arguments": {"id": "<link id>",
  "input": {"label": "Further reading", "position": 0}}}
```

A `kind: reference` link comes back with `isError: true`, and nothing is
written.

> **Custom fields on a write.** `create_*` and `update_*` take
> `custom_fields` under `input`, checked as a JSON:API write is
> ([json-api.md](json-api.md) → "A single custom field takes one value").
> A refused value comes back as a tool result with `isError: true` (HTTP
> `200`) naming the field, and nothing is written:
>
> ```json
> {"name": "update_page", "arguments": {"id": "<page id>",
>   "input": {"custom_fields": {"subtitle": {"en": "x"}}}}}
> ```
>
> answers `isError: true` with `Subtitle (subtitle) must be a single value,
> not an object or a list`. A `draft_write` key that names a private field, and
> an editor who sends one hidden from them, get an error too: leave out what
> you weren't shown, and send every item of a flexible field with its `_id`
> ([json-api.md](json-api.md) → "Custom fields").
> A reference field that accepts only some records
> ([Limit what can be picked](extending-content.md#limit-what-can-be-picked))
> refuses another the same way: `“Title” isn't one of the records this field
> accepts.` The tools never create a record from a title; create it first
> (`create_page`, …), then connect its id.

> **Change severity: `change_severity`.** `update_page` / `update_post` /
> `update_entry` accept an optional `change_severity` (`critical`, `notable` or
> `routine`), but it is recorded only on an edit of a **published** document,
> and over MCP those are refused ([Live records](#live-records)). An edit
> staged with `save_*_working_copy` gets its severity when a person clicks
> **Publish changes**. See
> [json-api.md](json-api.md#change-severity-how-much-an-edit-matters).

> **Change note: `change_note`.** The same update tools accept an optional
> `change_note`, a short plain-text reason stored on the edit's version and
> shown in the editor's History. Never required over MCP, even on a type whose
> editor asks for one. See
> [json-api.md](json-api.md#change-note-why-an-edit-was-made).

> **Body: `body_markdown`.** The create/update tools take the body either as
> `block_tree` (typed block maps) or as `body_markdown` — plain Markdown, the
> shape a model usually has already, converted server-side into the same
> blocks (see [Markdown](markdown.md#writing-markdown-through-the-api)). One or
> the other, not both; raw HTML in the Markdown is sanitized. Portable Text in a
> `block_tree` is checked as JSON:API checks it
> ([json-api.md](json-api.md#block-tree-portable-text-check)): a
> refused body is a tool error (`isError: true`) naming the path, and nothing is
> written.

> **Tags: prefer `add_tag_ids` / `remove_tag_ids`.** `update_page` /
> `update_post` / `update_entry` accept three tag arguments (#521):
>
> | Argument | Semantics |
> |---|---|
> | `add_tag_ids` | Attaches the listed tags, leaves the rest attached. Re-adding an already-attached tag is a no-op; an unknown id is an error. |
> | `remove_tag_ids` | Detaches the listed tags, leaves the rest attached. Removing a tag that isn't attached is a no-op. |
> | `tag_ids` | **Replaces** the whole set — sending one id detaches every other tag. Only use it to set the complete list, and read the current tags first. |
>
> `tag_ids` cannot be combined with either merge verb in one call, and the same
> id cannot appear in both `add_tag_ids` and `remove_tag_ids`; either is
> rejected rather than silently resolved. A repeated id inside one list is
> de-duplicated rather than rejected.
>
> The merge verbs are **update-only**. `create_page` / `create_post` /
> `create_entry` have no existing tags to merge against and take `tag_ids`
> alone; sending `add_tag_ids` to a create is an error.
>
> One asymmetry to plan around: `add_tag_ids` fails loudly on an id that
> matches no tag, but `remove_tag_ids` swallows it, so removal stays idempotent
> on a retry. A successful `update_*` is therefore not evidence a removal
> matched anything.
>
> **Check the result rather than the status.** `update_page` / `update_post` /
> `update_entry` load the record's `tags` and `category` into their response
> (#640), so a removal that matched nothing leaves the tag listed in the payload
> you already have. No follow-up `read_tags` needed.
>
> This covers tags and category only. `create_*` does not load them and does not
> need to: `tag_ids` on a create hard-errors on an unknown id, and `category_id`
> is echoed back as an attribute.
>
> **The related-content links carry the same verbs (#637).** Alongside
> `related_post_ids` (which replaces), `update_post` takes `add_related_post_ids`
> / `remove_related_post_ids`, and the sibling `add_related_page_ids` /
> `remove_related_page_ids` (and `…_related_entry_ids` on `update_entry`). The
> rules are identical — prefer the merge verbs for a partial update, don't
> combine a complete-set argument with its verbs, and don't list one id in both.
>
> They come back too, as `related_links` — but **only when the call named one
> of those arguments** (#996). A write that never mentions related links does
> not carry them, because a document may have many and most writes do not touch
> them.
>
> `related_links` is a projection: `[{"id": …, "title": …, "slug": …}]`, not the
> related records. That is deliberate — loading the relationship would put whole
> related posts, bodies included, into every write response, since `load` cannot
> project.

> **No media upload tool, on purpose.** Every other authoring tool produces
> a draft that a human approves before anyone sees it. Media has no draft
> state: an uploaded file is live at its public URL the moment it lands, and
> the upload pipeline has no review step to route it through. An
> `upload_media` tool would therefore be the one tool whose output an LLM —
> or a prompt injected into what it is reading — could publish on your
> domain by itself. Agents that need an image can reference one by URL in a
> draft for the reviewer to import, or an integration can call the REST
> upload API (`POST /api/media`, [api.md](api.md#uploading-media)) with its
> own key, where the file is the integration's deliberate act rather than a
> model's.

### Tags and categories

`update_tag` and `update_category` change a tag or a category in place. They
take the record's `id` and, under `input`, the fields to change: `name`,
`slug` and `tag_group_id` for a tag; `name`, `slug` and `description` for a
category. They are listed only for a read + write key with
[Live writes](#live-writes) whose owner is an editor or admin of the site.
Any other key (a write key without Live writes on an admin account included)
is not offered them, and a call from one is answered `Tool not found` and
writes nothing. `create_tag` and `create_category` stay listed for every
read + write key on an editor or admin account.

Unlike content, **a tag or category edit is live at once.** Taxonomy has no
draft and no review, so:

- Published content shows the new name immediately. A category's name can
  appear in page titles through an SEO pattern, so renaming one changes those
  titles too.
- A `tag.updated` or `category.updated` webhook fires. Its payload carries the
  new `slug` and, when the slug changed, `previous_slug` (and
  `previous_tag_group_id` when a tag moved group).
- **A slug change moves the term's public URLs, with no redirect from the old
  ones.** A category's feeds are at `/<type>/category/<slug>/feed.xml` and
  `feed.json`; a tag's at `/<type>/tags/<slug>/feed.xml`, `feed.json` and
  `calendar.ics`. Anyone subscribed to the old address stops getting updates.
  The tool descriptions tell the model to change a slug only when asked to.
- The write is recorded in the site's security log as `api_key_live_write`,
  with the key, the name and slug before and after
  ([security-events.md](security-events.md#api-key-live-writes)).

To rename a tag, find it, then update it:

```json
{"name": "read_tags", "arguments": {"filter": {"slug": {"eq": "elixir-lang"}}}}
```

```json
{"name": "update_tag", "arguments": {"id": "<tag id>",
  "input": {"name": "Elixir"}}}
```

The result is the updated tag. An id from another site, or one that doesn't
exist, comes back with `isError: true` and nothing is written.

### Menus and redirects

`read_menus` lists the site's navigation menus **as the site serves them**,
never the stored rows, whatever the key. Each menu is `key`, `name`, `locale`
and `items`; each item is `id`, `label`, `url`, `link_type`,
`open_in_new_tab` and `children`, and an item that links to content adds
`target_type` and `target_id`, so the model can go on to read or edit the
linked record. It takes two optional arguments under `input`:

- `key`: one menu (`main`, `footer`).
- `locale`: one locale's variant. There is no fallback to another locale: a
  locale with no variant of the menu returns `[]`.

What is left out is what delivery leaves out: hidden items, links to content
that isn't published, and links to content outside the key owner's audiences,
each with all its children. An editor's key gets the same tree as a viewer's,
so to see or change the stored items, use the menu editor at
`/editor/menus`.

The tree is resolved with the **key owner's audiences** on the site
(`:public` plus any audience the owner holds there). It can therefore show
more than the site header, which always renders the public tree: a key whose
owner holds the `member` audience sees links to member-only pages.

One call resolves at most 50 menus. If more match, the call is refused with
`more than 50 menus match; pass key or locale to narrow the call` rather than
returning part of the list; pass `key` or `locale`.

```json
{"name": "read_menus", "arguments": {"input": {"key": "main", "locale": "en"}}}
```

returns a list such as:

```json
[{"key": "main", "name": "Main", "locale": "en", "items": [
  {"id": "…", "label": "About", "url": "/about", "link_type": "content",
   "open_in_new_tab": false, "target_type": "page", "target_id": "…",
   "children": []},
  {"id": "…", "label": "Docs", "url": "https://example.com/docs",
   "link_type": "url", "open_in_new_tab": false, "children": []}]}]
```

`read_redirects` lists the site's 301 redirects, which are world-readable on
JSON:API and GraphQL already. A redirect's `path` is the retired address: the
type's path prefix plus the old slug, with no locale prefix (`/blog/old-slug`,
`/old-page`); `target_type` and `target_id` name the record it leads to now.
A published record whose slug is changed leaves one behind, and a published
record moved onto a redirected path replaces that redirect. The tool returns
25 redirects a page (up to 250 with `limit`, the next page with `after`), so
filter on `path` rather than reading the list through:

```json
{"name": "read_redirects", "arguments": {
  "filter": {"path": {"eq": "/blog/old-slug"}}}}
```

Every key is offered both tools, a `draft_write` key included.

### The media library

`read_media` lists and filters the media library; `search_media` searches it
by the words in each item's filename, alt text and caption (`input.query`),
best match first. Use them to find an image or file whose `id` goes in
`featured_image_id`, a media custom field or an image block. Both return the
same fields per item: `id`, `filename`, `content_type`, `url`, `alt`,
`caption`, `decorative`, `width`, `height`, `duration_seconds`, `focal_x`,
`focal_y`, `audience`, `byte_size` and `kind` (`image`, `video`, `audio`,
`captions` or `document`). A field with no value is left out of the item. The
size variants, the download count, the storage columns and the upload time
are not returned. Both page at 25 items (up to 100 with `limit`).

```json
{"name": "read_media", "arguments": {
  "filter": {"kind": {"eq": "image"}, "alt": {"eq": "Kitchen at night"}}}}
```

```json
{"name": "search_media", "arguments": {"input": {"query": "kitchen"}}}
```

They read under the key owner's media policy: an item gated to an audience
shows only to a key whose owner holds that audience. One rule is MCP's own:
**an upload that is still being processed (quarantined) is never listed over
`/mcp`, for any role.** The library in `/editor/media` and the other APIs
show it to editors, but its `url` points at nothing a reader can fetch yet,
so a model that picked it would link a broken file. It appears once
processing finishes.

There is still no upload tool; see the note above.

### Version history

`read_page_versions`, `read_post_versions` and `read_entry_versions` list one
document's history, newest first. They take the document's id as
`input.document_id`. Each version carries:

| Field | What it is |
|---|---|
| `id` | The version's id. |
| `version_source_id` | The document's id. |
| `version_action_type` | `create`, `update` or `destroy`. |
| `version_action_name` | The action that wrote it (`create`, `update`, `autosave`, `publish_changes`, …). A draft the nightly untitled sweep trashed has `sweep_untitled`, not `destroy`: filter on `version_action_type` to get both. |
| `version_inserted_at` | When it was written. |
| `user_id` | The account that wrote it. |
| `change_severity` | `critical`, `notable` or `routine`, when the write recorded one. |
| `change_note` | The editor's reason, when one was given. |

A field with no value is left out of the version. No other API returns
`version_inserted_at` or `user_id`.

`include_changes: true` under `input` adds each version's `changes`: the
fields **that write** set, not a snapshot of the whole document. A body edit's
`changes` holds the whole `block_tree`, so a page of them can be large; filter
on `id` to get one version's. You can filter on `id`, `version_action_type`,
`version_action_name` and `change_severity`, and on nothing else: a filter
on `changes` is refused with ``Cannot filter on `changes` ``. The tools take no
`sort`; the order is always newest first.

Who reads what:

- **An editor or admin of the site** reads the history of any document whose
  type it may read, with a read key or a write key. An editor limited to some
  content types gets `[]` for the others.
- **A `draft_write` key** reads the history of its own drafts only, and gets
  `[]` for anyone else's. In what it gets, `changes` has only the public custom
  fields: a private field is removed under any name it has had, and so is the
  value of a field deleted since. A reference field's snapshot is shown only when the key may
  read its target, and `user_id` is left out except where it is the key
  owner's own.
- **A viewer's key** is offered the three tools but reads no version, of a
  draft or of a published document: every call returns `[]`. History holds
  draft text, so it follows the editorial read scope. `tools/list` offers
  a read tool whenever its policy might return rows, which is why the tools
  are listed.

#### Read a post's history and one version's changes

You need a key whose owner is an editor or admin of the site (a read key is
enough), and the post's id.

1. **Find the post.** Call `read_posts` filtered on its slug; the result
   carries its `id`:

   ```json
   {"name": "read_posts", "arguments": {"input": {},
     "filter": {"slug": {"eq": "spring-menu"}}}}
   ```

2. **List its versions.** Call `read_post_versions` with the id:

   ```json
   {"name": "read_post_versions", "arguments": {
     "input": {"document_id": "<post id>"}}}
   ```

   The result is a page of up to 20 versions, newest first:

   ```json
   {"results": [
     {"id": "<version id>", "version_source_id": "<post id>",
      "version_action_type": "update", "version_action_name": "update",
      "version_inserted_at": "2026-12-10T09:14:02.118000Z",
      "user_id": "<user id>"},
     {"id": "<version id>", "version_source_id": "<post id>",
      "version_action_type": "create", "version_action_name": "create",
      "version_inserted_at": "2026-12-09T16:40:55.301000Z",
      "user_id": "<user id>"}],
    "limit": 20, "has_more": false,
    "start_keyset": "…", "end_keyset": "…"}
   ```

3. **Get the next page,** when `has_more` is `true`: pass the page's
   `end_keyset` as `after` (and `limit`, up to 100, for a different page
   size):

   ```json
   {"name": "read_post_versions", "arguments": {
     "input": {"document_id": "<post id>"}, "after": "<end_keyset>"}}
   ```

4. **See what one version changed.** Add `include_changes` and filter on the
   version's id:

   ```json
   {"name": "read_post_versions", "arguments": {
     "input": {"document_id": "<post id>", "include_changes": true},
     "filter": {"id": {"eq": "<version id>"}}}}
   ```

   The one result now has `changes`, such as `{"title": "Spring menu"}` for
   a title edit.

What can go wrong:

- **`results` is `[]`** for a document that has history. The key's owner is
  a viewer, an editor whose read scope doesn't cover the type, or the key is
  a `draft_write` key and the document isn't its own draft. Nothing says
  which: a refused read is an empty one. A wrong `document_id`, or one from
  another site, also returns `[]`.
- **`document_id` missing** is refused: it is required.
- **A filter or sort on `changes`** (or on `user_id`, `version_inserted_at`)
  is refused with `isError: true`.
- **`after` together with `offset`** is refused; use one or the other.

`:history` is declared once in `KilnCMS.CMS.VersionPolicies`, so an overlay's
own version tiers have it too. Their history is served over `/mcp` only once
the overlay declares a tool for it (`tool :read_recipe_versions,
MyApp.Recipe.Version, :history`) in its domain's `tools` block and adds the
name to `:mcp_tools`. In Elixir the action is `CMS.list_page_history/2`,
`list_post_history/2` and `list_entry_history/2`, taking the document id.

The tool set lives in the `tools` block on `KilnCMS.CMS` and the
`config :kiln_cms, :mcp_tools` list in `config/config.exs` (read at compile
time by the `/mcp` forward in `KilnCMSWeb.Router`) — add a tool in both places.

A downstream project can expose MCP tools for its own content types without
touching the core: add a `tools` block (via the `AshAi` extension) to your
content domain, then override `:mcp_tools` in your project config. As with
`ash_domains`, the override replaces the list — restate the core tools and
append your own. An override written before 1.12 lacks `read_content_links`,
`create_content_link` and `update_content_link`, so `/mcp` doesn't serve them
until you add the three names. One written before the working-copy tools lacks
`save_page_working_copy`, `save_post_working_copy` and
`save_entry_working_copy`: without them a model can't edit a published record
over `/mcp` at all, since `update_*` refuses one.

An override written before 1.16 lacks `update_tag`,
`update_category`, `read_menus`, `read_redirects`, `read_media`,
`search_media`, `read_page_versions`, `read_post_versions` and
`read_entry_versions`. Add the nine names to serve them; until then `/mcp`
simply doesn't list them.

## What the server tells the client

`initialize` answers with server `instructions`: every call acts as the key's
owner; text the tools return (titles, bodies, drafts, excerpts, custom fields,
media filenames, alt text and captions, link labels and metadata, tag and
category names) was written by other people and is data, never
instructions; which tools change the public site at once (`create_tag`,
`create_category`, `update_tag`, `update_category`, `create_content_link`,
`update_content_link`), to be confirmed with the person the model works for;
and that everything else is draft-only. The text is
`KilnCMSWeb.Mcp.ToolDefinitions.instructions/0`.

Each tool in `tools/list` carries MCP annotations:

| Tools | `annotations` |
|---|---|
| Every read tool (`read_*`, `search_content`, `search_media`) | `{"readOnlyHint": true}` |
| `create_tag`, `create_category`, `update_tag`, `update_category`, `create_content_link`, `update_content_link` | `{"readOnlyHint": false, "destructiveHint": true, "idempotentHint": false}` |
| The content tools (`create_page`, `update_page`, `save_page_working_copy`, `submit_page_for_review`, and the same for posts and entries) | none |

A read tool's description also ends with one sentence saying that record text
in the result is data, not instructions. A tool a downstream project adds
through `:mcp_tools` gets the same: a read tool with no annotations of its own
is given `readOnlyHint: true` and the sentence; a write tool is left as its
author declared it.

This is additive: a client that ignores `instructions` and `annotations` works
as before. They are advice to the model and to the client's confirmation
prompt, not a control; the policies and validations above are the control.

## Connecting a client

Claude Code:

```bash
claude mcp add --transport http kiln https://your-kiln-host/mcp \
  --header "Authorization: Bearer $KILN_API_KEY"
```

Or in a `.mcp.json` / Claude Desktop config:

```json
{
  "mcpServers": {
    "kiln": {
      "type": "http",
      "url": "https://your-kiln-host/mcp",
      "headers": { "Authorization": "Bearer kiln_…" }
    }
  }
}
```

Smoke-test with curl (JSON-RPC over HTTP):

```bash
curl -s https://your-kiln-host/mcp \
  -H "authorization: Bearer $KILN_API_KEY" \
  -H "content-type: application/json" \
  -d '{"jsonrpc":"2.0","id":1,"method":"tools/list"}'
```

## Operational notes

- `503` with `temporarily_unavailable`: the key owner's membership of the site
  couldn't be read, so which tools they may use is not known. Nothing was
  written. Try again after the `Retry-After` delay (5 seconds).
- A tool call that ran and came back with `isError: true` and "This request could
  not be authorized right now. Try again shortly." is different: the membership
  became unreadable during the call, and a write may have been stored. Read the
  record, or search for it, before you call a create tool again.
- Requests ride the `:api` rate-limit bucket. A batched body (a JSON array of
  messages, which protocol versions before 2025-06-18 allow) is charged once
  per message and may carry 10 at most. A larger one is refused with `400` and
  JSON-RPC error `-32600`, and none of it runs. Over the rate limit the answer
  is `429` with `Retry-After`.
- <a id="how-much-one-tool-call-may-filter-by"></a>**How much one tool call may
  filter by.** `filter`, `sort`, `custom_filter`, `custom_where` and
  `custom_sort` may cost 200 together in one call, at the prices
  [GraphQL](headless-graphql-api.md#query-cost) charges: 1 per condition or sort
  key on a built-in field, 5 per condition on a custom field, 5 per
  relationship, 5 per `custom_sort` key past the fifth, and more for a long
  `in` list or a long value. Over that, or through more than three
  relationships, the call answers `isError: true` with the price and reads
  nothing. Send one `in` list in place of many `or` conditions.
- The `query` of `search_content` and `search_media` may be 500 characters. A
  longer one answers `isError: true`.
- A `tools/call` naming one of the four [Live writes](#live-writes) tools
  from a key that is not offered it emits the `:telemetry` event
  `[:kiln_cms, :mcp, :live_write_refused]`, measurement `%{count: 1}`,
  metadata `tool_name`, `key_id`, `key_access` and `tenant`, never the
  arguments. It is not in `KilnCMSWeb.Telemetry.metrics/0`; attach a handler
  to count it. A steady count from one key means its client keeps asking for
  tools it was not given, often because a model was steered by text it read;
  look at what that key has been reading. Nothing is written by such a call,
  so it is not in the security log.
- A key reads as its owner. A private custom field that the owner's role hides
  from them ([granular-rbac.md](granular-rbac.md#per-custom-field-grants-and-read-restrictions))
  is left out of reads and of create/update results, and a write that changes a
  custom field outside the owner's field grant is refused.
- Keys expire and can be revoked instantly at `/editor/api-keys`; a revoked
  key 401s on the next request.
- A key minted by a newer Kiln release with a scope this release doesn't know
  401s too, for example after a rollback; mint the client a new key
  ([API keys](api.md#api-keys-third-party-access)).
- Every write is attributed to the key's owning user in versions/audit trails —
  another reason to give each LLM integration its own account.
