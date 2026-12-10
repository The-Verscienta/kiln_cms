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

## Added

<a id="yearly-byday-ordinals"></a>

- **Yearly ordinal BYDAY up to ±53 (#2863).** Since #2750, `FREQ=YEARLY` with an ordinal BYDAY and no BYMONTH counts within the year, as RFC 5545 defines it, and in that scope ordinals up to ±53 are meaningful: RFC 5545 §3.8.5.3's "every 20th Monday of the year" is `FREQ=YEARLY;BYDAY=20MO`. The bound now follows the ordinal's scope: ±1..53 within a year (YEARLY without BYMONTH), ±1..5 within a month (MONTHLY, and YEARLY with BYMONTH). `0` is refused everywhere. The check runs once the whole rule is read, so the bound is right whatever order the parts come in, and a refusal names the bound that applies ("must be 1..5 or -1..-5 in a monthly rule"). An nth weekday a year doesn't have (a 53rd Monday in a 52-Monday year) is no date that year, not some other Monday.

<a id="recurrence-start-warning"></a>

- **The event editor warns when the start date isn't one of the rule's dates (#2862).** RFC 5545 calls a DTSTART that doesn't match its RRULE undefined. Kiln, python-dateutil and rrule.js don't show it; some calendar clients, Google among them, show it as an extra first occurrence. Since #2750 more rules have such a start (a yearly `BYDAY=2TU` from a March date means January's second Tuesday), so the site's listing and a subscriber's calendar could disagree about the first date without anyone noticing. The content editor now shows a note under the recurrence field: "The start date isn't one of this rule's dates. The first date shown will be …; some calendar apps also show the start date." The date comes from the same expansion the site uses (`KilnCMS.Events.Occurrences.first_unless_start/2`), in the event's time zone, and follows every edit. The note never blocks a save, and doesn't show when either value has its own error. There is no button to move the start to the first date yet.

## Changed

<a id="search-gate-server-timing"></a>

- **`GET /api/search` times the term-evidence gate as its own `gate` metric, and `fuzzy` no longer includes it (#3760).** When a section's keyword leg finds nothing and the gate is on (`SEARCH_TERM_GATE`, `KilnCMS.Search.term_gate/0`), the fuzzy step first asks the gate whether the query is junk or a typo. Its time used to count toward `fuzzy;dur`, so a slow gate and a slow trigram read looked the same: one production install saw `fuzzy` at 1.3 s for a nonsense query and could not tell which half it was.
  - **New metric.** `Server-Timing` now sends `gate;dur=…` right after `fuzzy`, summed over the sections that ran the gate, and only when at least one did. `KilnCMS.Search.global_report/2` reports the same time as `timings[:gate]`.
  - **Changed meaning.** `fuzzy;dur` and `timings[:fuzzy]` are now the trigram reads alone. A dashboard or script that compares `fuzzy` across this upgrade will see it drop with no work saved; add `gate` to the new figure to compare like with like.
  - **Not a leg.** The gate is never listed in `incomplete` (or `report.partial`), and a deadline that cuts the fuzzy step loses the gate's time with it, as it always lost fuzzy's.
  - No migration, no setting.

<a id="compound-prefilter-whole-span"></a>

- **The compound search leg reads only rows whose names hold every word of a rewrite, not any one of them (#3760).** The compound leg finds a record by a name written spaced or joined differently (`huangqi` for Huang Qi). Before its per-row phrase match it skips rows by their stored name lexemes, and that check used to pass a row holding any one lexeme of any rewrite. On a catalog of pinyin names, most rows share a syllable such as `qi`, so the check passed nearly everything and the leg took about a second per search on one production install. A row now passes only if it holds every lexeme of at least one rewrite, and the title half rechecks the title the same way, before the phrase match. The check is built once per query, not per row. Only split rewrites change: `huangqi` → `huang qi` now needs both words, while a joined rewrite (`huang qi` → `huangqi`) is one lexeme and filters as before.
  - **Narrower in one case.** A custom field flagged both `searchable` and `names_record` is stored once, wherever its text first appears. When its value equals the record's SEO title, SEO description, SEO keywords, excerpt, one of its blocks' text, or an earlier `searchable` field that is not a name, or when a `SearchableFields` extractor rewrites it, or (an Entry) its own type leaves a same-named field unflagged, the text is not among the record's stored names. Before, such a record could still pass the check through another of its names sharing a word with the rewrite; now the compound leg does not find it by that name. The keyword legs still find it by the repeated text. See [search-roadmap.md](../search-roadmap.md) ("Custom fields").
  - No migration, no setting, nothing to re-index.
