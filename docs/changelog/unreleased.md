# KilnCMS Unreleased — full release notes

The long-form entries behind the Unreleased section of
[CHANGELOG.md](../../CHANGELOG.md), as they were written when each change
merged. `CHANGELOG.md` carries the one-line summary of each; this file
carries the reasoning.

## Upgrade notes

<a id="form-time-fields-upgrade"></a>

- **Add a Time or Date and time form field only once every node runs 1.14.1.** `time` and `datetime` are new values of `FormField.field_type`. No migration. They ship at least one release after that column became a `KilnCMS.Types.KnownAtom` (#2262), so 1.14.0 loads the row and skips the field ([New values in an atom column](../releasing.md#new-values-in-an-atom-column)).
  - **During a rolling deploy.** An older node leaves the field off the form and out of the schema, and drops any value posted for it, with no error even when the field is **Required**: a booking can arrive without its time. Wait until the deploy has finished before adding one.
  - **Before rolling back.** The same applies to every form with such a field. Switch those forms off first. The fields and the stored entries are kept; the older builder doesn't show the fields, and they work again after the next upgrade.
  - **The 1.13 line and earlier.** A release from before the switch (v1.13.2 and earlier) has no such skip: a page with such a form answers 500 when it is drawn, and so does a submission that fills one in. Delete the fields before rolling back that far.

## Added

<a id="form-time-fields"></a>

- **Forms can ask for a time, or a date and a time.** Forms had a Date field but no way to ask for a time, so a booking form had to take it as free text. The builder's palette now has **Time** (`time`) and **Date and time** (`datetime`) after **Date**. See [Build a booking request form](../forms.md#build-a-booking-request-form).
  - **On the page.** They render as `<input type="time">` and `<input type="datetime-local">`: the browser's own picker, in the visitor's date format and 12- or 24-hour clock, with no script.
  - **What is accepted.** `14:30` and `2026-12-01T14:30` (or with a space), which is also how they are stored, emailed, exported and sent to webhooks. `:00` seconds are accepted and dropped; other seconds are refused. The two new refusals are `must be a time (HH:MM)` and `must be a date and time (YYYY-MM-DDTHH:MM)` in JSON, and a translated sentence on the page.
  - **No time zone.** The value is the time the visitor picked, and nothing converts it. Elixir's ISO 8601 parsers read a UTC offset and drop it, which would store `14:30+02:00` as 14:30, so the value is matched against a strict pattern first and an offset is refused.
  - **Conditional logic.** Both can be tested with **is**, **is not**, **is empty** and **is not empty**, and the builder offers the matching picker for the value. **is greater than** and **is less than** are not offered: the rule engine and its browser twin order neither a time of day nor a datetime without seconds, and both are shared with custom fields.
  - **Not included.** Kiln does not check that a time is free, in the future or within opening hours.
  - **Clients.** The `type` union of `FormField` in `@kiln-cms/client` and the `kiln_client` docs list both. Clients were already told to show an unknown `type` as a text input; a visitor then has to type the stored format.
