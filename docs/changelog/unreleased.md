# KilnCMS Unreleased — full release notes

The long-form entries behind the Unreleased section of
[CHANGELOG.md](../../CHANGELOG.md), as they were written when each change
merged. `CHANGELOG.md` carries the one-line summary of each; this file
carries the reasoning.


## Breaking

<a id="open-now-by-appointment"></a>

- **Open now: a place that is by appointment only answers `by_appointment`, not `open`.** A front end that read `status` and missed the `by_appointment` flag beside it told visitors they could walk in. In `GET /api/content/:type/:slug/open-now`, within such a place's hours:
  - **Before:** `"status": "open", "by_appointment": true`. **After:** `"status": "by_appointment", "by_appointment": true`. Outside its hours it is `closed`, as before.
  - One with no times in its week was `unknown` with the reason `no_hours`. It is now `by_appointment` at any time, except where a special date says otherwise.
  - The guide already asked clients to treat a `status` they don't know as `unknown`; one that does says neither open nor closed until it handles the new value. See [Open now](../api.md#open-now).

## Added

<a id="open-now-fuller-answers"></a>

- **Open now also says why a place is closed, whether it closes soon and today's hours.** Each place in `GET /api/content/:type/:slug/open-now` has three more answers. `reason` is `break`, `special_date` or `outside_hours` for a closed place, where it used to be `null`. `closing_soon` is `true` in the last 30 minutes before it closes, for a break too. `today` has the date there, its hours, and whether they are the week's or a special date's or range's. The editor's line follows (*On a break, reopens 1 pm*, *Closing soon, at 5 pm*). See [Open now](../api.md#open-now).
