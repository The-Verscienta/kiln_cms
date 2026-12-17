# KilnCMS Unreleased — full release notes

The long-form entries behind the Unreleased section of
[CHANGELOG.md](../../CHANGELOG.md), as they were written when each change
merged. `CHANGELOG.md` carries the one-line summary of each; this file
carries the reasoning.

## Upgrade notes

<a id="api-key-last-used-upgrade"></a>

- **One migration adds the nullable `api_keys.last_used_at` column (#2523).** It only adds a column, so a node on the previous release ignores it.
  - Existing keys start with no recorded use, so until each key's next request the security posture's **API keys** check counts it from its creation date. Right after the upgrade, every key created more than 90 days ago shows as unused and the check reads **Review**; each key clears on its next request.
  - No new setting, nothing breaking. See the [API key entry](#api-key-last-used).

## Added

<a id="api-key-last-used"></a>

- **API keys record their last use (#2523).** Each API key now records the last time it authenticated a request, on every surface that takes a key: JSON:API, GraphQL, `/mcp`, the change feed, the visual-editing bridge socket and `POST /api/keys/rotate`. The time is written at most once an hour per key.
  - **Operations → API keys** shows it in a new **Last used** column ("Never" for a key that hasn't been used).
  - The security posture page's **API keys** check (`core.api_keys`) now flags a key **not used for 90 days**, counting from its creation if it has never been used, instead of any key created more than 180 days ago. A key used every day no longer turns the check to Review just for being old. The 365-day expiry finding is unchanged.
  - The check's JSON facts gain `unused_for_90_days`; `older_than_180_days` is still reported but no longer changes the result.
  - Recording a use never fails a request; the first request per key each hour makes one short inline write, and a failed write is tried again a minute later. A rotated key's successor starts with no recorded use.
  - See *API keys* in [security-posture.md](../security-posture.md), *API keys (third-party access)* in [api.md](../api.md) and the [upgrade note](#api-key-last-used-upgrade).

<a id="sdk-security-notices"></a>

- **Security notices for the plugin SDK (#2626).** A security notice on kilncms.dev that named `kiln_plugin`, the plugin SDK built into Kiln, used to match nothing: the core check read only `kiln_cms`, and the plugin check read only installed plugins. **Security notices for Kiln** (`core.security_notices`) now also places those notices against the SDK version this build loaded.
  - When a notice lists affected ranges per package, the check reads the SDK's own range.
  - A covering notice is **Fix now** at any severity: "A security notice covers the plugin SDK this Kiln bundles (kiln_plugin 1.7.0)." Updating Kiln updates the SDK.
  - A notice that can't be placed, or an SDK version that can't be read while a notice names it, is **Unknown**.
  - The JSON report gains the facts `sdk_version`, `sdk_affected`, `sdk_unplaceable` and `sdk_notices`. System's **Updates** card shows the same answer and now links to the guide.
  - [ADR 0117](../decisions/0117-a-security-notice-matches-on-its-affected-range-alone-and-patched-versions-are-only-displayed.md) records the rule for every notice: the affected range alone decides, and patched versions are only displayed. No migration, no setting. See *Security notices for Kiln* in [security-posture.md](../security-posture.md).

<a id="people-list-field"></a>

- **A person (`:user`) custom field can hold several people (#2681).** Choose **Several people** on a User field, and optionally set **How many people** (`min_items`/`max_items`).
  - Each person a writer adds is checked against the site's people; a refusal names the position, for example "item 2 must be a person on this site". A person listed twice is kept once, and the editor's order is kept.
  - Someone who has since left the site stays in the list, shown as **Unavailable**, until an editor removes them; adding them again later is refused.
  - The field is private, like any person field. Readers allowed to see it can filter with `has`, `has_all`, `has_none` and `count`; it can't be sorted.
  - Narrowing the field back to **One person** keeps the first person of each list.
  - No migration. See *Let a person field hold several people* in [extending-content.md](../extending-content.md).

<a id="list-field-columns"></a>

- **List fields in the content list and in exports (#2679).** Lists of values, multiple selects and lists of people can be picked as content list columns. A cell shows the items joined with ", ".
  - The filter row offers **Has**, **Doesn't have**, **Number of items** (an exact count) and **is empty**. Lists of date-times offer only the last two.
  - CSV export joins the items with `"; "` and applies the formula-injection guard to each text item, so `=cmd; mint` exports as `'=cmd; mint`. JSON export gives the list as an array.
  - List fields that saved column choices used to leave out now appear in the column picker. Nothing is added to a saved view by itself.
  - See [extending-content.md](../extending-content.md).

<a id="formulas-read-lists"></a>

- **Formulas read list fields (#2682).** `sum`, `avg` (new), `min` and `max` spread a list into its items. `count` (new) counts the items that are not blank.
  - `min` and `max` compare numbers; when there is no number, they compare dates and date-times, applying any offset first.
  - `join(" / ", tags)` puts the separator between the items.
  - Anywhere a list is read as text (interpolation, `upcase`, a title template), its items are joined with ", ". A title can read "Mint, Sage blend". A slug pattern's `[field:tags]` slugifies the items: `mint-sage`.
  - This changes what existing formulas, titles and slugs produce; see the [Changed entry](#formulas-read-lists-change). See *Read a list in a formula* in [extending-content.md](../extending-content.md).

## Changed

<a id="formulas-read-lists-change"></a>

- **Formulas, titles and slugs now read list fields instead of skipping them (#2682).** A formula, title template or slug pattern that read a list field used to treat it as empty. It now reads the items, as described in [Formulas read list fields](#formulas-read-lists).
  - Stored computed values are not backfilled: each record picks up the new value on its next save (or fire). The field page's formula note says so too.
