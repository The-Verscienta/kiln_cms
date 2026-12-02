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

<a id="form-date-limits-upgrade"></a>

- **Set date and time limits on form fields only once every node runs 1.14.1.** The expand-only `add_form_date_time_limits` migration adds the nullable `time_zone` to `forms` and six columns to `form_fields`. Five are nullable. The sixth, `no_past`, is `NOT NULL DEFAULT false`, so a 1.14.0 node can still add fields. Existing forms have no limits and behave as before.
  - **During a rolling deploy.** A 1.14.0 node ignores the limits: its page has no `min`, `max` or `step` for them, its schema has no `limits`, and it accepts a date or time outside them. A field it duplicates loses its limits, and a form it duplicates also loses its time zone.
  - **After a rollback to 1.14.0.** The same applies to every form with limits, so check new bookings by hand, or switch those forms off first. Don't undo the migration. The settings are kept, and apply again after the next upgrade. Saving a field on 1.14.0 keeps its limits. So does changing its type there: the ones its new type doesn't take have no effect, block no edits and aren't copied, and changing the type in the 1.14.1 builder clears them.
  - **Rolling back further.** 1.13.x and earlier can't use Time or Date and time fields at all; see the entry above.

## Added

<a id="form-time-fields"></a>

- **Forms can ask for a time, or a date and a time.** Forms had a Date field but no way to ask for a time, so a booking form had to take it as free text. The builder's palette now has **Time** (`time`) and **Date and time** (`datetime`) after **Date**. See [Build a booking request form](../forms.md#build-a-booking-request-form).
  - **On the page.** They render as `<input type="time">` and `<input type="datetime-local">`: the browser's own picker, in the visitor's date format and 12- or 24-hour clock, with no script.
  - **What is accepted.** `14:30` and `2026-12-01T14:30` (or with a space), which is also how they are stored, emailed, exported and sent to webhooks. `:00` seconds are accepted and dropped; other seconds are refused. The two new refusals are `must be a time (HH:MM)` and `must be a date and time (YYYY-MM-DDTHH:MM)` in JSON, and a translated sentence on the page.
  - **No time zone.** The value is the time the visitor picked, and nothing converts it. Elixir's ISO 8601 parsers read a UTC offset and drop it, which would store `14:30+02:00` as 14:30, so the value is matched against a strict pattern first and an offset is refused.
  - **Conditional logic.** Both can be tested with **is**, **is not**, **is empty** and **is not empty**, and the builder offers the matching picker for the value. **is greater than** and **is less than** are not offered: the rule engine and its browser twin order neither a time of day nor a datetime without seconds, and both are shared with custom fields.
  - **Not included.** Kiln does not check that a time is free. Limits on the past and on opening hours are [their own entry](#form-date-limits).
  - **Clients.** The `type` union of `FormField` in `@kiln-cms/client` and the `kiln_client` docs list both. Clients were already told to show an unknown `type` as a text input; a visitor then has to type the stored format.

<a id="form-date-limits"></a>

- **Date, Time and Date and time form fields can have limits.** A booking form accepted dates in the past and times outside opening hours. **Field settings** now has **Limits** for these three types. See [Date and time limits](../forms.md#date-and-time-limits).
  - **The limits.** **No past dates**, **Earliest date** and **Latest date** are for a date or a date and time. **Earliest time**, **Latest time** and **Slot length (minutes)** are for a time or a date and time, and apply on every day. Both ends of a range are accepted. The server checks every limit after it has checked that the value is real. The refusals are `must not be in the past`, `must be on or after …`, `must be on or before …`, `must be no earlier than …`, `must be no later than …` and `must be a time every … minutes from …` in JSON, and a translated sentence on the page.
  - **Which "now".** A form value has no time zone, and there is no per-site setting. Each form can now have a **Time zone** (**General** tab); if it's empty, the deployment's zone applies (`config :kiln_cms, KilnCMS.Events, time_zone:`, UTC unless set). Only **No past dates** uses it. With UTC, a form in New York would refuse a booking for the same evening once it is midnight in UTC. A **Time** alone has no date, so it has no such limit.
  - **In the browser.** The native inputs get matching `min`, `max` and `step`. HTML has no daily hours for `datetime-local`, so it gets only the outer edges. It counts steps from `min`, or from the input's `value` attribute when there is no `min`, so an input with slots always has one. With **No past dates**, `min` starts at the beginning of today, not the current minute, so it can't shift the slots. A page with such a field changes its `ETag` each day. A cached page can only have an older `min`, and the server still checks.
  - **What is refused in the builder.** A slot length that doesn't divide evenly into 24 hours is refused, because the browser counts steps across midnight and would drift from the server. So are an earliest value after the latest (hours can't cross midnight), times with seconds, and a limit on a type that doesn't take it. Changing the type in the builder clears the limits. Duplicating a field or a form keeps them.
  - **API and clients.** Each field in `GET /api/forms/:slug` gains `limits`: `null`, or the six limits and the `time_zone` that `no_past` uses. Today's date isn't in it, so a cached schema stays correct. `min`, `max` and `step` stay numbers, and `null` for these types. `@kiln-cms/client` adds `FormField.limits` and `FormFieldLimits`, and the `kiln_client` docs describe them.
  - **Storage.** New typed columns, not `min_value`, `max_value` and `step`: three numbers can't hold both a date range and a time range, and 1.14.0 refuses a range on these types.
  - **Not included.** Availability, double-booking, days of the week and holidays.
