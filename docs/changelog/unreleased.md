# KilnCMS Unreleased — full release notes

The long-form entries behind the Unreleased section of
[CHANGELOG.md](../../CHANGELOG.md), as they were written when each change
merged. `CHANGELOG.md` carries the one-line summary of each; this file
carries the reasoning.

## Upgrade notes

<a id="yearly-byday-ordinal-rollback"></a>

- **Rolling back past this release turns a yearly rule with a BYDAY ordinal beyond ±5 into a one-off event (#2863).** Until now the parser bounded every BYDAY ordinal to ±1..5, on purpose: `KilnCMS.CMS.FieldTypes.Recurrence.rule/1` answers `nil` for a rule it can't parse, so a rule saved under a wider parser silently becomes a single event on a release rolled back to a narrower one. This release widens the bound for `FREQ=YEARLY` without `BYMONTH` to ±1..53, so a rule such as `FREQ=YEARLY;BYDAY=20MO` saved now is unreadable to 1.15.x and older.
  - **What to do before rolling back.** Look for events whose rule has a yearly ordinal above 5 or below -5 and either accept that they show once, or change the rule first.
  - **Engine version.** `KilnCMS.Events.Recurrence.engine_version/0` goes from 3 to 4, so the first boot queues the occurrence backfill. Every rule that parsed before expands exactly as it did (the golden corpus checksum without the new rows is unchanged), so the backfill rewrites nothing.
  - No migration.

<a id="mcp-tools-override-new-names"></a>

- **A project that overrides `config :kiln_cms, :mcp_tools` must add the nine new tool names (#3340, #3341, #3343, #3344).** The override replaces the core list, so a tool missing from it is declared on `KilnCMS.CMS` but never served or listed. Add `update_tag`, `update_category`, `read_menus`, `read_redirects`, `read_media`, `search_media`, `read_page_versions`, `read_post_versions` and `read_entry_versions`. A project that doesn't override the list gets them with the upgrade.
  - No migration. Rolling the pin back is safe: an older release just doesn't serve the tools.
  - Overlay content types get the `:history` read on their own version tiers automatically (it is declared in `KilnCMS.CMS.VersionPolicies`); exposing it over `/mcp` still needs a `tool` in the overlay's domain and its name in `:mcp_tools`.

## Added

<a id="yearly-byday-ordinals"></a>

- **Yearly ordinal BYDAY up to ±53 (#2863).** Since #2750, `FREQ=YEARLY` with an ordinal BYDAY and no BYMONTH counts within the year, as RFC 5545 defines it, and in that scope ordinals up to ±53 are meaningful: RFC 5545 §3.8.5.3's "every 20th Monday of the year" is `FREQ=YEARLY;BYDAY=20MO`. The bound now follows the ordinal's scope: ±1..53 within a year (YEARLY without BYMONTH), ±1..5 within a month (MONTHLY, and YEARLY with BYMONTH). `0` is refused everywhere. The check runs once the whole rule is read, so the bound is right whatever order the parts come in, and a refusal names the bound that applies ("must be 1..5 or -1..-5 in a monthly rule"). An nth weekday a year doesn't have (a 53rd Monday in a 52-Monday year) is no date that year, not some other Monday.

<a id="recurrence-start-warning"></a>

- **The event editor warns when the start date isn't one of the rule's dates (#2862).** RFC 5545 calls a DTSTART that doesn't match its RRULE undefined. Kiln, python-dateutil and rrule.js don't show it; some calendar clients, Google among them, show it as an extra first occurrence. Since #2750 more rules have such a start (a yearly `BYDAY=2TU` from a March date means January's second Tuesday), so the site's listing and a subscriber's calendar could disagree about the first date without anyone noticing. The content editor now shows a note under the recurrence field: "The start date isn't one of this rule's dates. The first date shown will be …; some calendar apps also show the start date." The date comes from the same expansion the site uses (`KilnCMS.Events.Occurrences.first_unless_start/2`), in the event's time zone, and follows every edit. The note never blocks a save, and doesn't show when either value has its own error. There is no button to move the start to the first date yet.

<a id="mcp-update-taxonomy"></a>

- **`/mcp` can rename tags and categories: `update_tag` and `update_category` (#3344).** They take the record's `id` and any of `name`, `slug` and `tag_group_id` (tags) or `name`, `slug` and `description` (categories), and are listed for the same keys as `create_tag`/`create_category`: a read + write key whose owner is an editor or admin. Taxonomy has no draft, so unlike every content tool these **go live at once**: published content shows the new name, a category name in an SEO title pattern changes those titles, and a `tag.updated` or `category.updated` webhook fires with `previous_slug` when the slug moved. A slug change moves the term's feed URLs (and a tag's `calendar.ics`) **with no redirect** from the old ones; the tool descriptions tell the model to change a slug only when asked. Over `/mcp` the update runs as a bulk update with no row loaded, so the webhook and the delivery-payload bust now decline the atomic form there and read the stored row, which is how `previous_slug` stays right. See [MCP](../mcp.md#tags-and-categories).

<a id="mcp-read-menus-redirects"></a>

- **`/mcp` can read the site's menus and redirects: `read_menus` and `read_redirects` (#3343).** `read_menus` returns each menu's **delivered** tree (key, name, locale, nested items with `label`, `url`, `link_type`, `children`, and `target_type`/`target_id` for a content link), never the stored rows, for every key: hidden items, links to unpublished content and links outside the key owner's audiences are left out with their children, as on the site. It is a new generic action, `Menu.delivered` (code interface `CMS.list_delivered_menus`, over `KilnCMS.CMS.Menus.delivered/3`), because a row filter on menu items can't prune subtrees or check each target's publish state. Two things differ from the site header: the tree is resolved with the key owner's audiences, where the header always uses the public one, and there is no locale fallback (a locale with no variant returns `[]`). A call resolves at most 50 menus and is refused past that rather than truncated; pass `key` or `locale`. `read_redirects` lists the world-readable 301 redirects (`path` is the type prefix plus the old slug, no locale prefix), 25 a page, so filter on `path`. See [MCP](../mcp.md#menus-and-redirects).

<a id="mcp-read-media"></a>

- **`/mcp` can find media to attach: `read_media` and `search_media` (#3340).** They list or search the library under the key owner's media policy and return the fields a model picks an asset by (`id`, `filename`, `content_type`, `url`, `alt`, `caption`, `decorative`, dimensions, duration, focal point, `audience`, `byte_size` and `kind`), not the size variants, download count, storage columns or upload time. **Quarantined uploads are never listed over `/mcp`, for any role** (`Preparations.ExcludeQuarantinedOnMcp`), though the editor's library and the other APIs still show them to editors: their `url` doesn't serve a file yet. There is still no upload tool. See [MCP](../mcp.md#the-media-library).

<a id="mcp-version-history"></a>

- **`/mcp` can read a document's version history: `read_page_versions`, `read_post_versions` and `read_entry_versions` (#3341).** They take `document_id` and list its versions newest first, 20 a page (up to 100, next page by `after`), each with `id`, the action that wrote it, `version_inserted_at`, `user_id`, `change_severity` and `change_note`. No other API returns `version_inserted_at` or `user_id`. `include_changes: true` adds each version's `changes`: the delta of that write (the whole `block_tree` on a body edit), not a snapshot. They can't filter or sort on `changes`, since the masking of private fields runs after the query. The tools read a new `:history` action in `KilnCMS.CMS.VersionPolicies` (`CMS.list_page_history/2` and siblings) under the existing version read policy:
  - editors whose read scope covers the type, and admins, read any document's history, with a read or a write key;
  - a `draft_write` key reads its own drafts' history only, with private custom fields and unreadable reference snapshots removed from `changes` and other people's `user_id` blanked (`MaskVersionFields` now masks every reader below editor);
  - a viewer's key, and an editor outside its read scope, is offered the tools but always gets `[]`: ash_ai lists a read tool whenever its policy might return rows.

  See [MCP](../mcp.md#version-history).
