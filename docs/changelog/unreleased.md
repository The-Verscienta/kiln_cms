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
