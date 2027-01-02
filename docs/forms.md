# Forms

Admin-defined **public forms** (contact, signup, feedback — the Drupal
Webform / WordPress forms workflow): build a form and its typed fields at
`/editor/forms` (admin-only), place it on content with the **form block**,
and review submissions in the same builder.

## Model

- `Form` — name, public `slug`, description, `active` flag, success message,
  optional `redirect_url` (#2264, see
  [Send visitors to another page after they submit](#send-visitors-to-another-page-after-they-submit)),
  optional `notify_email`, `notify_contents` (`:default`, `:include` or
  `:omit`: whether that mail holds the answers or only a link, #3826, see
  [Choose what the notification contains](#choose-what-the-notification-contains)),
  optional submitter autoresponder (subject/body +
  on/off toggle — see Side effects below), and `challenge` (`:off`, the
  default, or `:always`), whether visitors must complete a human-verification
  check (#2249, see [Abuse protection](#abuse-protection)). Also an
  optional `time_zone`, which decides when a date has passed (see
  [Date and time limits](#date-and-time-limits)) and which zone the builder
  shows the schedule in. Since #2264 and #2265 it also has:
  - `opens_at` and `closes_at`, the open/close schedule, stored in UTC
    (see [Open and close a form on a schedule](#open-and-close-a-form-on-a-schedule));
  - `max_entries` (1 to 1,000,000) and `max_entries_per_email` (1 to 1,000),
    the entry limits (see [Limit how many entries a form takes](#limit-how-many-entries-a-form-takes));
  - `closed_message`, up to 4,000 characters, shown in place of the fields
    while the form is closed (see [Say why a form is closed](#say-why-a-form-is-closed));
  - `retention_days` (0 to 3,650): empty uses the site default, `0` keeps
    entries forever, and a number deletes each entry that many days after
    it arrived (see [Delete old entries automatically](#delete-old-entries-automatically)).

  Each is empty by default, so an existing form behaves as before.
- `FormField` — machine name (the key in each submission), label, type
  (see [Field types](#field-types)), required flag, options (`select`,
  `radio`, `checkboxes`), `min_value` / `max_value` / `step` (`number`,
  `rating`), the [date and time limits](#date-and-time-limits) (`date`,
  `time`, `datetime`), help text, order, and an optional `condition` that shows or
  hides the field based on earlier answers (#2262, see
  [Show or hide a field based on an earlier answer](#show-or-hide-a-field-based-on-an-earlier-answer)).
- `FormSubmission` — the coerced `data` map, a moderation `status`
  (`new`/`reviewed`/`spam`) and `spam_score`, what the human-verification
  check decided (`challenge`: `passed`, `missing`, `wrong_host`,
  `unavailable`, or empty when the form asked for none), plus a timestamp.
  **Privacy-first: no IP, no user agent** (rate limiting uses the IP
  transiently). Admin-only to read, moderate, or delete; deleting a form
  removes its submissions. A form with submissions is closed at once and
  deleted after a backup; if that job is killed before it deletes (a
  deploy, or its 150-minute limit), a form that was active is opened again
  at the next sweep after the limit, unless someone changed it since or
  another delete of it is queued ([Backups before an editor operation](backups.md#backups-before-an-editor-operation)).
  Entries can also be deleted on a schedule
  ([Delete old entries automatically](#delete-old-entries-automatically))
  or by email address ([Erase entries by email address](#erase-entries-by-email-address)).
- `FormFile` — a file a visitor sent with a submission, through a **File
  upload** field (#2263, see [Take a file on a form](#take-a-file-on-a-form)).
  The submission's `data` holds the file's name; this row holds where the
  file is. The file is in private storage, admin-only to download, and goes
  with its submission, whichever of the ways above that is deleted. See
  [Data flows](data-flows.md) for what is kept and for how long.
- `FormSpamSettings` — one row per org, a disallowed-keyword list for the
  spam scorer below. Admin-only, never delivered.
- `SiteEmbedSettings` — one row per org, this org's default `frame-ancestors`
  allowlist for forms that set none of their own (below). Admin-only, never
  delivered — same shape as `FormSpamSettings`.
- `SiteFormRedirects` — one row per org, the other sites its forms may
  redirect to (#2264). Admin-only; the list itself is never delivered.
- `FormRetentionSettings` — one row per org, how long this site keeps form
  entries by default (#2265): `retention_days` from 1 to 3,650, or empty
  (no row) to keep them forever. Admin-only to read and write. The daily
  retention job reads it as its own system actor, `:form_retention`, which
  may only read it.

All four are edited on **`/editor/forms/settings`**
(`KilnCMSWeb.FormSettingsLive`, #1232), linked from the Forms page. The first
two used to be reachable only through the generic Ash Admin resource UI, which
`config/prod.exs` compiles out — so on a production deployment neither had any
in-product UI at all.

## Field types

Every value is validated server-side whatever the client did, on the on-site
form, the embed and `POST /api/forms/<slug>` alike. Blank optional values are
dropped (nothing stored). A list or object sent for a single-value type is
refused as "is not valid", and so is a value with a null character (U+0000)
in it, on any field type; line breaks and tabs are kept. A body that isn't
valid UTF-8 is refused with a `400` before any field is read.

| Type | Accepts | Stored in `data` (and in the `form.submitted` webhook) |
| --- | --- | --- |
| `string`, `text` | any text, trimmed | string |
| `email` | an email address | string |
| `integer` | a whole number | integer |
| `number` | a decimal number, within `min_value`/`max_value`, on a `step` grid (counted from `min_value`, else 0) when set. `+5` and `-0` pass; `.5`, `5.`, `1_000`, `1e3`, `nan`, `inf` and over-long strings do not | integer when whole (`1.0` is stored as `1`), otherwise a float |
| `rating` | a whole number from 1 to `max_value` (1 to 10, default 5); `"3"` or `3`, never `3.5`. Changing `max_value` later does not re-check stored answers | integer |
| `boolean` | a checkbox | boolean |
| `date` | an ISO 8601 date | string |
| `time` | a 24-hour time, `14:30`. `14:30:00` passes; other seconds, AM/PM and a UTC offset (`14:30Z`) do not | string, `"14:30"` |
| `datetime` | a date and a 24-hour time, `2026-12-01T14:30`, with a space instead of the `T` if you like. The same rule for seconds and offsets as `time` | string, `"2026-12-01T14:30"` |
| `select`, `radio` | exactly one of the field's `options` | string |
| `checkboxes` | any of the field's `options`: a JSON array, repeated `name[]` pairs, or one string. Duplicates collapse and the order follows `options`. Required means at least one; `[]` and `[""]` count as blank | list of strings |
| `phone` | digits with `+ ( ) - .` and spaces; 6 to 15 digits, at most 32 characters. Stored as typed, not normalised | string |
| `url` | an `http` or `https` URL with a host, no credentials (`http://a@b` is refused), at most 2048 bytes. `javascript:` and `data:` are refused | string |
| `hidden` | free text, trimmed | string |
| `file` | one file, on the HTML form only: a PDF, a Word, Excel or PowerPoint file, or an image, up to 5 MB. `POST /api/forms/<slug>` takes none. See [Take a file on a form](#take-a-file-on-a-form) | string: the file's name, cleaned. Never the file or an address for it |

In the builder's **Add a field** palette the types are labeled **Single line
text** (`string`), **Paragraph text** (`text`), **Email**, **Number**
(`integer`), **Checkbox** (`boolean`), **Date**, **Time**, **Date and
time** (`datetime`), **Dropdown** (`select`),
**Radio buttons** (`radio`), **Checkbox group** (`checkboxes`), **Phone**,
**Web address** (`url`), **Number (range)** (`number`), **Rating**,
**Hidden field** (`hidden`) and **File upload** (`file`). A `page_break` is not in the palette and asks
nothing: it splits the form into steps, added with **Add page break** (see
[Split a form into steps](#split-a-form-into-steps)).

Things to know:

- **`hidden` is submitter-controlled.** It is a plain input the visitor (or a
  script) can change; the server does not require it to equal `default_value`.
  Use it for tracking hints such as UTM parameters, never for anything you
  would trust (a price, a role, an id). A hidden field cannot be `required`.
- **Webhook and export shapes.** `form.submitted` `data` can now hold lists
  (`checkboxes`) and numbers (`number`, `rating`, `integer`) as well as
  strings and booleans: receivers that assumed every value is a string need
  updating. The entries CSV joins a list with `, `, and its existing formula
  guard prefixes a cell starting with `=`, `+`, `-` or `@` with `'`, so a phone
  number such as `+1 555 0100` or an option beginning with `=` exports as
  `'+1 555 0100`. Notification emails, the autoresponder and the Entries tab
  show a list as `a, b`.
- **Unknown future types.** The set of types grows additively. A client that
  renders the schema should fall back to a plain text input for a `type` it
  does not know.
- **A `time` or `datetime` has no time zone.** It is the time the visitor
  read and picked, stored as they picked it, and Kiln never converts it. A
  value with a UTC offset is refused rather than stored as a different time,
  so a front end must not send the output of `toISOString()`. See
  [Build a booking request form](#build-a-booking-request-form).
- **Upgrade: add a `file` field only once every node runs the release that
  has it.** An older node skips the field, even a **Required** one, and
  stores no file. See
  [Before you upgrade or roll back file fields](#before-you-upgrade-or-roll-back-file-fields).
- **Upgrade: do not add a `time` or `datetime` field until every node runs
  v1.14.1.** A node on v1.14.0 skips such a field: it
  leaves it off the form and drops any value sent for it, even when the
  field is **Required**, so a booking arrives without its time. The same
  happens after a rollback, so switch off or hide those forms before one.
  The fields are kept, and work again once you upgrade. Before rolling back
  to v1.13.x or earlier, delete them: there, a page with such a form answers
  500.
- **Upgrading to v1.9.0: do not use the types it added until every node
  runs it.** A node on v1.8 cannot load a form field whose type it does
  not know, so the public form fails to load there. Rolling back to v1.8
  likewise breaks every form that uses a new type (remove those fields
  first). Existing forms are unaffected: the new columns are nullable and
  nothing is backfilled.
- **From v1.14.0 on, a type a newer release adds is skipped, not
  fatal.** `field_type` is now a `KilnCMS.Types.KnownAtom` (#2262), so a
  field whose type the running release doesn't know is left out of the public form,
  the schema, submissions, the autoresponder's tokens and the builder (its
  machine name stays taken), and the CSV export lists its stored answers
  under a `(renamed or removed)` column. The rest of the form keeps
  working. That covers a node running beside a newer one, or after a
  rollback to v1.14.0 or later. Releases before v1.14.0 still fail to load such
  a form, which is why the next new type ships at least one release later
  ([New values in an atom column](releasing.md#new-values-in-an-atom-column)).

## Date and time limits

A **Date**, **Time** or **Date and time** field can refuse answers outside
the limits you set. Every limit is optional, and a field without any accepts
every real date or time. You need the **admin** role.

1. Open the form in the builder and click the field on the preview.
2. Under **Limits** in **Field settings**, fill in the ones you want. Each
   one saves when you leave its input (the checkbox when you click it), and
   the preview then uses it:

   | Limit | Fields | What it accepts |
   | --- | --- | --- |
   | **No past dates** (`no_past`) | Date; Date and time | Today or later; for a date and time, this minute or later |
   | **Earliest date**, **Latest date** (`earliest_date`, `latest_date`) | Date; Date and time | Dates from one to the other, both included |
   | **Earliest time**, **Latest time** (`earliest_time`, `latest_time`) | Time; Date and time | Times from one to the other, both included, on every day |
   | **Slot length (minutes)** (`slot_minutes`) | Time; Date and time | Every so many minutes from **Earliest time** (midnight if it's empty), starting again each day |

3. If you ticked **No past dates**, check the time zone named under it. To
   change it, open the **General** tab, fill in **Time zone** with an IANA
   name such as `Europe/London`, and click **Save**.

With **Earliest time** 09:00, **Latest time** 17:00 and **Slot length** 30, a
visitor can choose 09:00, 09:30 and so on up to 17:00. **Latest time** is the
last start time: set it to 16:30 if a 30-minute visit must end by 17:00.

Things to know:

- **The server decides.** It checks every limit, on the page, in the embed
  and on `POST /api/forms/<slug>`. The browser's own input gets matching
  `min`, `max` and `step` attributes where HTML has them. HTML has no daily
  hours for a date and time, so there the browser stops only answers before
  the first day's earliest time or after the last day's latest. The server
  refuses the rest with a message, and the visitor's answers stay filled in.
- **Only No past dates uses the time zone.** It is the form's **Time zone**,
  or the deployment's when that is empty:
  `config :kiln_cms, KilnCMS.Events, time_zone:`, which is UTC unless set.
  Set one unless that is right for you. With UTC, a form in New York refuses
  a booking for this evening once it is midnight in UTC. The other limits
  compare dates and times as written, and no answer is ever converted.
- **A Time field has no date, so it can't refuse the past.** With separate
  **Date** and **Time** fields, today at 09:00 is still accepted at 15:00.
  Use one **Date and time** field when that matters.
- **A slot length must divide evenly into 24 hours**: 15, 20, 30, 45, 60 and
  90 do, 50 does not. The browser counts a date and time's slots on across
  midnight, so any other length would give different slots each day.
- **Hours can't cross midnight.** 22:00 to 02:00 is refused.
- **Changing a field's type clears its limits.** Duplicating a field or a
  form keeps them, and a duplicated form keeps its time zone.
- **A limit doesn't change what is already there.** Stored entries are not
  checked again. Saving doesn't check the **Default value** either: one
  outside the limits is filled in on the form, then refused unless the
  visitor changes it.
- **Upgrade: set limits only once every node runs v1.14.1.** A node on
  v1.14.0 or earlier ignores them and accepts any real date or time, and so
  does a rollback. The settings are kept, and apply again once you upgrade.
  v1.13.x and earlier can't use **Time** or **Date and time** fields at all
  (see above).

## Rendering

The `:form` content block references a form by slug:

- **On-site** pages render the live form server-side (inputs per field, a
  visually-hidden honeypot) POSTing to `/forms/<slug>`; a successful
  submission shows the form's success message on a thank-you page in the
  site's layout (header, footer, branding), for the same site and in the same
  language as the form. A form with a redirect sends the visitor on instead
  ([Send visitors to another page after they submit](#send-visitors-to-another-page-after-they-submit)).
  A submission to a form that is unknown or no longer
  active gets a 404 in the same layout. An inactive form renders
  nothing (a form or field edit drops the site's cached pages on every node
  at once, and a page that renders a form carries the form in its `ETag`, so
  a revalidating client sees the edit too). The exception is an inactive form
  with a closed message, and a form outside its schedule: the block shows the
  message in place of the fields
  ([Say why a form is closed](#say-why-a-form-is-closed)). Kiln's own text in the form (the
  **Submit** label, "required", **Select…**, error messages, the
  human-verification widget) is in the article's language, the one its
  `<article lang>` declares, which a fallback page can make differ from the
  reader's `<html lang>`. On a multilingual site the block posts to
  `/<locale>/forms/<slug>` in that language, the default language's included
  (`/en/forms/<slug>`), so a refused submission re-renders and the thank-you
  page answers in the language the visitor was reading. A single-language
  site and the editor previews post to the bare `/forms/<slug>`. A theme
  stylesheet or analytics rule that matched the form by its `action` should
  match the `.kiln-form` class instead.
- **Fired `:web` artifacts** carry `<div data-kiln-form="<slug>"></div>` —
  headless frontends fetch the schema from `GET /api/forms/<slug>` (fields,
  labels, types, options, honeypot field name, submit URL, and the
  human-verification widget's details in `challenge` when the form asks for
  a check) and POST JSON to `/api/forms/<slug>` (`{ok: true}` or
  `{ok: false, errors: {...}}`). Each field in the schema carries `min`,
  `max` and `step`: a number's own settings, `1` and the star count (5 when
  unset) for a rating, and `null` for every other type. A `date`, `time` or
  `datetime` field with [limits](#date-and-time-limits) has them in `limits`
  instead (`null` for every other field). It has `no_past`, `earliest_date`,
  `latest_date`, `earliest_time`, `latest_time` and `slot_minutes`, with
  `null` for each one that isn't set, and `time_zone`, the zone `no_past`
  uses. Today's date isn't included: work it out in that zone when you draw
  the form. An input with slots needs a `min` at the first slot:
  without a valid one, a browser counts them from the input's own value. For
  a `time`, that is `earliest_time` or `00:00`. For a `datetime`, it needs a
  date too, such as `2026-12-01T09:00`: the later of `earliest_date` and
  (with `no_past`) today, or `0001-01-01` with neither. When the form asks
  for a check, the POST carries the widget's token as `_kiln_challenge` and
  the answer adds `challenge` (`"verified"` or `"held"`); see
  [Headless sites](human-verification.md#headless-sites). The placeholder is
  the same whatever the form's human-verification setting. Each field also
  carries its `condition` (`null` when it has none), and a JSON answer lists
  under `discarded` the fields whose values were dropped because their
  condition hid them; see
  [Headless front ends](#headless-front-ends). Since #2264 the schema also
  says whether the form takes submissions now (`accepting`,
  `closed_message`, `opens_at`, `closes_at`), and a closed form's POST
  answers a 422 with `closed: true`; see
  [Closed forms over the API](#closed-forms-over-the-api).
- **The form's own page**, `GET /forms/<slug>` (#2138), renders an active
  form with no content around it: its name, description and fields inside the
  site's layout. See [below](#share-a-form-at-its-own-address). An inactive
  form with a closed message renders that message there instead of a 404.
- **A form with a field condition** loads one more small script, which
  shows and hides its fields as the visitor answers; with no script every
  field is shown. See
  [Without JavaScript, and in previews](#without-javascript-and-in-previews).
- **A form split into steps** by page breaks draws each step as a
  `<fieldset>` headed by its title, and the same script shows one step at a
  time; with no script every step is shown. See
  [Split a form into steps](#split-a-form-into-steps).

**A submission is read from the request body.** `POST /forms/<slug>` and
`POST /api/forms/<slug>` take the form's slug from the path and everything
else from the body: the field values, the honeypot, `locale`, the
human-verification token and the embed marker. The rendered form, the embed
and both client libraries already send them there. A value sent in the query
string of the POST is not read, and a field whose machine name is `slug`
receives the visitor's answer, not the form's slug.

`locale` records the language the submission was sent in. A value the
submission's `locale` attribute refuses, such as one longer than 255
characters, is recorded as no language; the submission itself is stored and
answered as usual. A language the site doesn't serve (say `de-AT`) is
recorded as sent, since a headless front end may serve its own.

## Build a booking request form

A form can ask visitors when they want to come. You need the **admin** role.

1. Open **Forms** (`/editor/forms`), create a form and open it.
2. Under **Add a field**, click **Date and time**. Visitors pick both in
   one input. To ask for them side by side instead, add a **Date** and a
   **Time** and set each one's **Width** to **Half**. Separate fields can't
   refuse a time that has already passed today.
3. In **Field settings**, give the field a **Label** (such as *When would
   you like to come?*) and tick **Required**. Say which time zone and
   opening hours apply in **Help text**: *Monday to Friday, 9:00 to 17:00,
   London time.*
4. Under **Limits**, tick **No past dates**, set **Earliest time** to 09:00
   and **Latest time** to 16:30, and set **Slot length (minutes)** to 30.
   Check the time zone named under **No past dates**; you can change it in
   the **General** tab. See [Date and time limits](#date-and-time-limits).
5. Add **Single line text** and **Email** fields for the visitor's name and
   address.
6. To hear about each booking, fill in **Notify email** in the
   **Notifications** tab, and choose
   [what that email contains](#choose-what-the-notification-contains). To confirm the request to the visitor, turn on the autoresponder in the
   **Confirmations** tab, and use the field's token (`[field:datetime]`,
   unless you renamed the field) to repeat the time they asked for. See
   [Autoresponder](#autoresponder-468).
7. Place the form on a page with the form block, or share its own address.

The visitor's browser shows its own picker, in their own date format and
12- or 24-hour clock. The stored value, emails, entries, CSV export and
webhook always use `2026-12-01T14:30`.

**This takes requests; it does not manage a calendar.** Kiln checks that
the date and time are real and within the field's limits, not that they are
free. Two visitors can ask for the same time, and no limit covers days of
the week or holidays. Word the success
message and the confirmation as a request you will confirm. If you offer
only a few fixed times, use a **Dropdown** or **Radio buttons** listing
them instead of **Time**: the server then accepts nothing else.

## Save changes on the settings tabs

The form's own settings live on four tabs of the builder: **General** (name,
address, submit button, time zone, human verification, and under
**Availability** the schedule, entry limits, closed message and how long
entries are kept), **Notifications**,
**Confirmations** (success message, redirect, autoresponder) and **Embed**.
Unlike a field, which saves as you edit it, each of these tabs saves only when
you click its **Save** button. You need the **admin** role.

1. Open **Forms** (`/editor/forms`) and click the form's name. The builder
   opens on its **Fields** tab.
2. Click **General**, **Notifications**, **Confirmations** or **Embed**. The
   inputs show the stored settings.
3. Change what you need. A small dot appears after the tab's name in the tab
   bar while the tab holds a value you haven't saved (screen readers hear
   "Unsaved changes"). The builder keeps what you type while you stay on the
   page: switch to another tab and back, close a message, or have a save
   refused, and the inputs still show your values, not the stored ones.
   Typing a value back to what is stored clears the dot.
4. Click **Save** on that tab. The message *Saved.* appears, the dot goes,
   and the inputs now show what was stored.

**Save stores the tab you are on, and nothing else.** If you changed values on
two tabs, each tab shows its own dot; open each one and click its **Save**.
Saving one tab leaves the other tab's unsaved values, and its dot, as they
are.

**Leaving the page asks first.** While any tab holds an unsaved value,
reloading or closing the browser tab brings up the browser's own "leave
site?" prompt, and clicking a link within Kiln, such as **← All forms**, asks
*You have unsaved changes. Leave without saving?* in Kiln's own dialog. **Leave
without saving** loses every unsaved value; **Keep editing** stays on the page.

**It does not ask when a temporary admin role ends.** If that role was what let
you into the builder, the page closes at that moment and unsaved values are
lost, so save before then. If you are an admin of the site without it, the
builder stays open with your values. While it shows *We can't check your access
right now. Nothing is being saved until we can, so keep this page open.*,
nothing you type or click is taken in: wait until the notice has gone, then
check your latest changes and click **Save**. See
[What happens to an open page when a temporary role ends](account-administration.md#what-happens-to-an-open-page-when-a-temporary-role-ends).

**Renaming a field keeps your unsaved autoresponder text.** Kiln rewrites the
field's tokens in the stored autoresponder **Subject** and **Body** (see
[Autoresponder tokens follow a rename](#autoresponder-tokens-follow-a-rename)),
and it rewrites the same tokens in any **Subject** or **Body** text you typed
and haven't saved. When it changed unsaved text, the rename's notice adds
*Your unsaved autoresponder text now uses [field:<new name>].* Your other
unsaved values are kept as they are.

When a save is refused, nothing on that tab is saved and the message says
why. Fix the value it names and click **Save** again; the rest of what you
typed is still there. See [Redirect errors you can see](#redirect-errors-you-can-see)
for the **Confirmations** tab's redirect messages.

### When another admin saved the same settings

The builder does not show another admin's saves while you have it open.
Instead, **Save** reads the form again first and compares each setting the
tab submits with what your page started from: for a value you typed, the
stored value when you began typing it; for one you didn't touch, the value
the input shows. If any of them changed since, nothing on the tab is saved,
so your **Save** never writes over someone else's change unseen.

1. Click **Save**. Instead of *Saved.*, a red line above the button says
   which settings moved, for example *Another admin changed “Notify email”
   after you started editing. Check your changes and save again.*
2. Look at the tab. A setting you typed in still shows your value. A setting
   you didn't touch now shows the other admin's value.
3. Decide what should be stored and click **Save** again. This time the tab
   saves, the red line goes, and *Saved.* appears.

Only the settings on the tab you save are compared. Another admin changing
the **Notifications** address does not refuse a save on **General**, and your
save there leaves their address in place.

## Edit and rename form fields

Each field has a **label**, which visitors see, and a **machine name**, the
key its value is stored under in every submission. The machine name is also
what the CSV export's columns, the `form.submitted` webhook's `data`, the
`GET /api/forms/<slug>` schema and the autoresponder's `[field:<name>]` tokens
use. You can change it at any time, but a submission keeps the keys it was
received with, so read step 5 before renaming a field on a form that already
has entries.

You need the **admin** role: the Forms pages are admin-only.

1. Open **Forms** (`/editor/forms`) and click the form's name. The builder
   opens on its **Fields** tab, with the palette (**Add a field**), a preview
   of the form, and **Field settings** side by side on a wide screen. Each
   field on the preview shows its machine name in small monospace text under
   it.
2. Click a field on the preview. **Field settings** shows its **Label**,
   **Machine name**, **Type**, **Width**, **Required**, **Default value** and
   **Help text**, plus the settings its type takes: **Options — one per
   line** for a dropdown, radio buttons or a checkbox group; **Min**,
   **Max** and **Step** for a **Number (range)**; **Stars** for a rating; and
   **Placeholder** for every type but a checkbox, a dropdown, radio buttons,
   a checkbox group, a rating, a hidden field, a time and a date and time.
   A date, a time and a date and time also have
   [**Limits**](#date-and-time-limits).
3. Edit a value. Most inputs save as you type or choose; **Machine name**
   and the dates, times and slot length under **Limits** save when you leave
   the input. To save straight away, press Enter in any
   input or click **Save** at the bottom of the panel. After a save that
   changed something, the panel says **Saved.**, and a new machine name
   appears under the field on the preview.
4. If a value is refused, it stays in the input as you typed it, marked as
   invalid, with the reason underneath. Fix it and save again. A refused value
   does not hold up the other inputs: a label you change meanwhile still
   saves. Selecting another field or closing the panel discards the refused
   value and shows what is stored.
5. If entries already received carry the field's old name, the panel also
   says how many, for example *3 entries already received keep the old key
   “email”.* (*1 entry already received keeps …* for one). Kiln does not
   rewrite stored submissions on its own: entries received before the rename
   are keyed by the old name, and entries from now on by the new one. Under
   the line, **Rename the key in these 3 entries too** moves them to the new
   name if you ask; see
   [Rename the key in existing entries](#rename-the-key-in-existing-entries).
   The hint under **Machine name** links to this section (**How renaming
   works**).
6. If the **Confirmations** subject or body used the field's old token, the
   panel also says *The autoresponder now uses [field:topic] where it used
   [field:select].* (with the two names). Kiln has rewritten the template in
   the same save; see
   [Autoresponder tokens follow a rename](#autoresponder-tokens-follow-a-rename).

For example, renaming the dropdown `select` to `topic` on a contact form that
has two entries and an autoresponder subject of `Your question about
[field:select]`: the preview shows `topic` under the field, the panel says
*Saved.*, *2 entries already received keep the old key “select”.* and *The
autoresponder now uses [field:topic] where it used [field:select].*, the
**Confirmations** tab shows `Your question about [field:topic]`, and the next
submission is stored as `{"topic": "…"}` while the two earlier ones stay
`{"select": "…"}`.

How the entries line is worked out:

- **Counted by key, not by field.** The count is every entry of this form
  whose stored data has the old name as a key. Entries marked **Spam** count
  too, and so do entries left by an earlier field of the same name that was
  deleted. Entries received before the field existed don't carry its key, so
  they are not counted, and a form whose entries never had the key gets no
  entries line at all.
- **No count, no line.** If the count can't be read, the line is left out
  rather than shown without it.
- **Renaming back.** Renaming `full_name` back to `string` counts the entries
  that carry `full_name`. If none were received under that name, there is no
  entries line; the two earlier entries are under `string` again, the name
  the field now has.
- **How long it stays.** The lines stay in the panel until the next save of
  this field that changes something, a change to its **Conditional logic**
  included, or until you select another field. A save that changes nothing
  (pressing Enter on a value already stored) or one that is refused leaves
  them in place.

### Read entries after a rename

The **Entries** tab lists each submission's values under the current field's
label, with its machine name beside it, in the order the fields appear on the
form. A key that no current field has (left by a field that was renamed or
deleted) is not hidden: it appears in a dashed box headed **From a renamed or
removed field**, under its raw key.

So after the rename above, the two earlier entries show their value in that
box under `string`, and new entries show it under the field's label, with
`full_name` beside it.

Each **Export CSV** download is in the site's **Security log** as **Form
entries exported**, with who took it, the form and how many entries it held,
never what they say ([The security log](security-events.md#what-is-recorded)).

**Export CSV** on the same tab keeps the old keys too. After the current
fields' columns, in form order, it adds one column per old key the exported
entries carry, headed with the key and ` (renamed or removed)`, sorted by key,
then `status`, `spam_score`, `submitted_at` and `challenge`. An entry with no
value under a column leaves that cell empty. After the rename above, the
export's header is:

```csv
full_name,string (renamed or removed),status,spam_score,submitted_at,challenge
```

`challenge` is always the last column. It holds what
[human verification](human-verification.md) decided for the entry, the same
outcome as the **Verified** or **Held** badge on the **Entries** tab:

| Value | Meaning |
|---|---|
| `passed` | The visitor passed the check. The entry is marked **Verified**. |
| `missing` | The submission carried no token. Held in Spam. |
| `wrong_host` | The check was solved on a host the form doesn't accept, usually a headless site missing from `CHALLENGE_HOSTNAMES`. Held in Spam. |
| `unavailable` | The check couldn't be verified: the provider could not answer, this server could not run the check, or the site's own settings can't be used. Held in Spam. |
| *(empty)* | The form asked for no check. |

It comes after `submitted_at` so that an import or script reading the
earlier columns by position still finds them where they were before the
column was added. Like `status`, its header and values are English machine
names, whatever the admin's language.

The two earlier entries have their value in the `string (renamed or
removed)` column and an empty `full_name`; new entries are the other way
round. The suffix is always in English, whatever the admin's language,
because a spreadsheet or import script keys on the header the way it keys on
the machine names.

The extra columns come only from the entries being exported: with
**New**, **Reviewed** or **Spam** selected above the list, the export holds
only those entries (`?status=`), and only their old keys get a column. A
form whose fields were never renamed or removed, or a filter that leaves no
entry with an old key, exports exactly the current fields' columns, as
before.

### Autoresponder tokens follow a rename

Renaming a field rewrites every `[field:<old name>]` token in the
**Confirmations** subject and body to `[field:<new name>]`, in the same save
as the rename. Without that, the old token would render empty in every
confirmation email from then on, because no field has that name any more.

- **Exact tokens only.** Renaming `email` rewrites `[field:email]` and leaves
  `[field:email2]` alone.
- **On or off.** A template is rewritten whether **Email the submitter a
  confirmation** is ticked or not, so switching it on later does not find a
  token for a field that was only renamed.
- **One save.** If the template cannot be saved, the rename is refused too,
  and the field keeps its old name.
- **Older broken tokens stay.** A token left behind by a field deleted
  earlier, or by a rename before this release, is not repaired, and it does not
  hold up the rename of a different field. Fix it in the **Confirmations** tab;
  while the autoresponder is on, that tab refuses to save until every token
  names a current field whose answer the email may repeat
  ([Answers the autoresponder may repeat](#answers-the-autoresponder-may-repeat)).

The **Confirmations** tab says so under its list of tokens: *Renaming a
field updates its token here; a field used here can't be deleted while
confirmations are on.*

The builder reloads the **Confirmations** tab with the rewritten template, so
a later save there does not write the old token back. For the same reason, a
rename rewrites the tokens in any **Subject** or **Body** text you typed there
and haven't saved, and keeps that text; the notice then also says *Your
unsaved autoresponder text now uses [field:<new name>].* The rename's own
rewrite of the template does not count as another admin's change, so the
next **Save** on that tab goes through. See
[Save changes on the settings tabs](#save-changes-on-the-settings-tabs).

### What a rename does not carry over

- **Headless clients and webhook consumers.** `GET /api/forms/<slug>` and
  new `form.submitted` payloads carry the new name straight away; a frontend
  or integration that reads the old key needs changing at the same time.
- **Reusing an old name.** If you rename `email` to `work_email` and later
  give another field the machine name `email`, the old entries' `email`
  values show under that new field on the Entries tab, because the key
  matches it. **Export CSV** merges them the same way: they land in the
  `email` column, with no `email (renamed or removed)` column.

Both of these go away if you rename the key in the old entries too
(next section).

### Rename the key in existing entries

After a rename that leaves entries under the old key, you can move their
values to the new key, so the **Entries** tab and **Export CSV** show them
under the field again. It is opt-in: nothing changes until you click.

1. Rename the field (above). The panel says how many entries keep the old
   key, and shows **Rename the key in these 3 entries too** under it (*…in
   this entry too* for one).
2. Click it. A dialog asks you to confirm, naming the count and both
   keys. Click **Move values**.
3. The panel says *Renamed the key “email” to “work_email” in 3 entries.*
   The entries now read `{"work_email": "…"}`, exactly as if they had been
   received after the rename.

What it does, and does not, touch:

- **Every entry of this form holding the old key**: spam included, and
  values left by an earlier, deleted field of the same name too, since they
  were counted the same way. Other forms' entries are never touched.
- **A value is never overwritten.** An entry that already has a value under
  the new key (from an earlier field of that name) keeps both keys as they
  are, and the panel says so: *1 entry already had a value under
  “work_email” and keeps “email”.* Those entries still show the old key under
  **From a renamed or removed field**.
- **All or nothing.** The move is one database statement, recorded in the
  same transaction as its audit entry, so a form with many entries never ends
  up half renamed.
- **Outside Kiln, nothing changes.** `form.submitted` webhooks already sent,
  and CSV files already downloaded, keep the old key; integrations that
  stored them now differ from Kiln's copy. The builder cannot undo the move:
  to go back, rename the field back and click the button again.
- **The button acts only on the rename just made.** It disappears with the
  rename's notices (the next save of the field that changes something, or
  selecting another field). If the field has been renamed again since (by
  you in another tab, or by another admin), or another field has taken the
  old name, the move is refused with *The entries were not changed: the
  field's machine name has changed again since. Rename it once more to see
  what is left under the old key.* and nothing is written. Any other failure
  says *The entries could not be changed. Nothing was written.*
- **Audit.** Each move is recorded in the site's **Security log** as **Site
  setting changed** (`form_entries`), with who did it, the form, how many
  entries changed, and the old and new key.

**Swapping two names.** Machine names are unique, so swapping `a` and `b`
takes three renames: `a` to `tmp`, `b` to `a`, then `tmp` to `b`. Click
**Rename the key in these entries too** after each one, and each value stays
with its field. If you skip it on a step, the later steps find entries that
hold both keys and leave them alone rather than mix the values up.

You need the **admin** role, like the rest of the builder.

### Delete a field the autoresponder uses

While the autoresponder is on, Kiln refuses to delete a field whose
`[field:<name>]` token is in the **Confirmations** subject or body: every
confirmation from then on would show nothing where the value was. To delete
such a field (admin role):

1. Click the trash icon on the field in the preview and confirm **Delete this
   field?**. The field stays, and a message at the corner of the screen says
   *The autoresponder uses [field:email]: remove it from the Confirmations
   template first.* (with the field's name).
2. Open the **Confirmations** tab and either remove the token from **Subject**
   and **Body**, or untick **Email the submitter a confirmation**. Click
   **Save**.
3. Go back to **Fields** and delete the field again. It disappears from the
   preview.

The message is in the language you use the console in, like the rest of the
builder. So are the **Confirmations** tab's own refusals: *can't be blank
while the autoresponder is on* and *unknown token(s) [field:nope] — supported:
[form-name], [field:email]* (the tokens themselves are never translated). A
token for a field the form has, but whose answer this email never repeats, is
refused with *[field:message] can't be used: this email never repeats text a
visitor typed*
([Answers the autoresponder may repeat](#answers-the-autoresponder-may-repeat)).

With the autoresponder off, a field is deleted even if the template names it.
The token then stays in the template, and the tab refuses to save with the
autoresponder switched back on until you remove or replace it.

Moving a field to another form (changing its `form_id`, which the builder does
not offer) is refused the same way while the old form's autoresponder is on and
uses the field's token, with an error on `form_id`.

Changing a field's **Type** is refused in the same way when the email could
repeat the field's answer before and couldn't afterwards, for example a
dropdown turned into a single line of text. Under **Type** the panel says *the
autoresponder uses [field:topic], and never repeats this type of field: remove
it from the Confirmations template first*.

### Pre-select an option with a default value

**Default value** fills the field in before the visitor touches it. For a
text field that is whatever you type; for the types below, the builder says
under the input what the public form does with it:

| Type | Default value | Hint under the input |
| --- | --- | --- |
| Checkbox | `true` checks the box | *Use "true" to pre-check the box.* |
| Dropdown, radio buttons | one option, spelled exactly as in **Options**; that option starts selected | *Must match one of the options exactly to pre-select it.* |
| Checkbox group | one option, spelled exactly as in **Options**; that one box starts checked | *Must match one of the options exactly; that one box starts checked.* |
| Rating | a whole number of stars, from 1 to **Stars**; that rating starts selected | *A whole number of stars, from 1 to the maximum, to pre-select that rating.* |
| Time | a 24-hour time, such as `14:30` | *A 24-hour time, like 14:30, to fill it in.* |
| Date and time | a date and a 24-hour time, such as `2026-12-01T14:30` | *A date and a 24-hour time, like 2026-12-01T14:30, to fill them in.* |

Kiln refuses a default that would pre-select nothing, with the message under
**Default value**: for a dropdown, radio buttons or a checkbox group it must
be one of the options, spelled exactly (`Red` does not match an option
`red`, and a checkbox group takes one option, not a list); for a rating it
must be a whole number of stars from 1 to **Stars**, or to 5 when **Stars**
is empty (`3.5` and `03` are refused). An empty default is always allowed.

The check runs whenever you change the default, the options, the type or the
number of stars. So removing or respelling the option a default names, or
lowering **Stars** below it, is refused too: clear or change **Default
value** first. Kiln never clears a default for you. The check is on the
form field itself, so code that writes fields (an overlay or seed calling
`KilnCMS.CMS.create_form_field/2` or `KilnCMS.CMS.update_form_field/3`)
gets the same refusal, as an error on `default_value`.

#### A default saved before this check

An older release saved such defaults without a word, and they still
pre-select nothing. Kiln keeps them, and every other change to the field
(its label, **Required**, its place in the order) still saves. To find and
fix one (**admin** role):

1. Open **Forms** (`/editor/forms`), click the form's name, and click the
   field. Under **Default value**, **Field settings** says, for example,
   *Default matches no option: “Red” pre-selects nothing. Change it to one
   of the options, spelled exactly, or clear it.* A rating says *Default
   matches no rating: “7” pre-selects nothing. Use a whole number of stars
   from 1 to 5, or clear it.*
2. Change **Default value** to one of the options (or a star count), or
   clear it, and leave the input. The panel says **Saved.** and the note goes
   away.

Copying such a field, or duplicating its form, makes the copy without the
default, and says so: *The copy was made without the default value “Red”,
which pre-selects nothing.* when you copy the field, and *The field “colour”
was copied without its default value “Red”, which pre-selects nothing.*
after **Form duplicated (inactive until you activate it).**

### Reorder fields and copy a field

The order of the fields on the builder's preview is the order of the public
form. You need the **admin** role.

1. Open **Forms** (`/editor/forms`) and click the form's name. Hover over a
   field on the preview, or click it: a small toolbar appears at its top
   right, with a drag handle (arrows, labeled **Reorder field** and the
   field's label), a copy icon (**Duplicate field**) and a trash icon.
2. To move the field, drag it by the handle to its new place and drop it.
   The new order is saved as you drop, with no message. Once the form has
   two or more fields, the preview says so under the fields: *Drag a field
   by its arrows to reorder; the order saves as you drop.*
3. To copy the field, click the copy icon. The copy appears right after the
   original, with the same label and settings and the next free machine name
   (`email_2` for `email`, then `email_3`), and its settings open in **Field
   settings**. Rename it there.

A new order is saved whole or not at all. Moving a field rewrites the
position of every field that moved, and if any one of them is refused,
none of them is moved: the preview goes back to the saved order, and a
message at the corner of the screen names the field, for example *Couldn't
save the new order, so nothing was moved. Fix the field “topic” and try
again: Options: a select field must list at least one option.*

That happens when a field was saved by an older release with a setting
Kiln now refuses, here a dropdown with no options. Click the named field,
fix the setting its error names (in this example, enter at least one line
under **Options — one per line**), and drag again. A field copied just
before such a refusal is kept, sharing its original's place in the order
until the reorder succeeds.

A drag that would put another email field before the one the form's
confirmation email names is refused too, with *Couldn't save the new order, so
nothing was moved: the autoresponder uses [field:email], …*
([Answers the autoresponder may repeat](#answers-the-autoresponder-may-repeat)).

### Fix a field named website

The public form carries a hidden spam trap, an input named `website` that
people never see and spam bots fill in. A submission that fills it is thrown
away while the sender is told it went through. A field of your own with the
machine name `website` is filled by real visitors, so every submission that
answers it is thrown away the same way, and nothing tells you.

Kiln no longer lets a field take that name. A form that already has one
keeps rendering it, and its label, order, **Required** and other settings
still save, but the builder flags it until you rename it. You need the
**admin** role.

1. Open **Forms** (`/editor/forms`) and click the form's name. On the
   preview, the field shows **Reserved name**, with a warning icon, under its
   machine name.
2. Click the field. Under **Machine name**, **Field settings** says *“website”
   is reserved for spam protection: a visitor who fills this field has their
   submission discarded. Give it another machine name.*
3. Change **Machine name** to another name, for example `company_website`,
   and leave the input (or press Enter). The panel says **Saved.**, the new
   name appears under the field on the preview, and the **Reserved name** flag
   and the note go away.

The rename behaves like any other
([above](#edit-and-rename-form-fields)): `[field:website]` tokens in the
**Confirmations** template become `[field:company_website]`, and a headless
frontend that posts the old key needs the new one. The visitor's answers
that were thrown away before the rename are not stored anywhere, so there is
nothing to recover.

Until the field is renamed, Kiln refuses to change its **Type** (the
message is *is reserved for spam protection*, under **Machine name**), and a
renamed field cannot be named `website` again. Nothing changes for the spam
trap itself: `GET /api/forms/<slug>` still reports `"honeypot_field":
"website"`, and the public form still renders the hidden input.

### Fix a field named locale

A submission records the language it was sent in from a param named
`locale`, which a headless frontend sends in the request body (both client
libraries' `submitForm` / `submit_form` send their `locale` option that way).
A field of your own with the machine name `locale` posts its answer under that
same name, so the answer is also recorded as the submission's language. A
form asking *Preferred language* with a free-text answer of `Spanish,
please` records that as the language.

Kiln no longer lets a field take that name. A form that already has one
keeps working: it renders the field, the answer is stored with the entry like
any other, and `GET /api/forms/<slug>` lists the field. Until it is renamed,
the answer is also recorded as the submission's language, and the builder
flags the field. You need the **admin** role.

1. Open **Forms** (`/editor/forms`) and click the form's name. On the
   preview, the field shows **Reserved name**, with a warning icon, under its
   machine name.
2. Click the field. Under **Machine name**, **Field settings** says
   *“locale” is reserved for the submission's language: a visitor's answer to
   this field is also recorded as the language the submission was sent in.
   Give it another machine name.*
3. Change **Machine name** to another name, for example `preferred_language`,
   and leave the input (or press Enter). The panel says **Saved.**, the new
   name appears under the field on the preview, and the **Reserved name** flag
   and the note go away.

The rename behaves like any other
([above](#edit-and-rename-form-fields)): `[field:locale]` tokens in the
**Confirmations** template become `[field:preferred_language]`, entries
already received keep the old key, and a headless frontend that posts the
field's answer as `locale` needs the new name. It keeps sending `locale` for
the submission's language: that param, and the client libraries that send
it, are unchanged.

Until the field is renamed, Kiln refuses to change its **Type** (the message
is *is reserved for the submission's language*, under **Machine name**), and
no field can be named `locale` again.

### Errors you can see

| Message | Meaning |
| --- | --- |
| must be lowercase letters, digits and underscores, starting with a letter | The machine name has a capital, a space, a hyphen or another character outside `a-z`, `0-9` and `_`, or starts with a digit or underscore. |
| has already been taken | Another field on this form already has that machine name. Machine names are unique per form. |
| a select field must list at least one option | A dropdown's **Options** box is empty. Enter at least one option, one per line. A radio or checkbox group says "a radio field …" or "a checkboxes field …" instead. |
| options can't be blank | An **Options** line is empty. |
| options must be unique | Two **Options** lines are the same. |
| a checkboxes field can have at most 50 options | A checkbox group lists more than 50 options. |
| can't be more than the maximum (…) | A **Number (range)** field's **Min** is above its **Max**. |
| must be greater than zero | A **Number (range)** field's **Step** is zero or negative. |
| must be a whole number from 1 to 10 | A rating's **Stars** is not a whole number from 1 to 10. |
| must match one of the options exactly | A dropdown's, radio buttons' or checkbox group's **Default value** is not one of its **Options**, spelled exactly; or a change to **Options** or **Type** would leave it so. Clear it or pick an option. See [Pre-select an option with a default value](#pre-select-an-option-with-a-default-value). |
| must be a whole number from 1 to … (under **Default value**) | A rating's **Default value** is not a whole number of stars from 1 to its **Stars** (5 when empty); or a change to **Stars** or **Type** would leave it so. |
| a hidden field can't be required | Hidden fields are filled by the page or a script, never by the visitor, so **Required** is refused on them. |
| is reserved for spam protection | The machine name `website` is the honeypot input's, so no field of any type can take it, whether you add, rename or retype a field. A field that already has it is refused a change of **Type** too; give it another machine name first. See [Fix a field named website](#fix-a-field-named-website). |
| is reserved for the submission's language | The machine name `locale` is the param a submission's language is recorded from, so no field of any type can take it, whether you add, rename or retype a field. A field that already has it is refused a change of **Type** too; give it another machine name first. See [Fix a field named locale](#fix-a-field-named-locale). |
| Couldn't save the new order, so nothing was moved. Fix the field “topic” and try again: … | Shown when you drag a field: one of the fields that moved was refused, so no field was moved. See [Reorder fields and copy a field](#reorder-fields-and-copy-a-field). |
| The autoresponder uses [field:email]: remove it from the Confirmations template first. | Shown when you delete a field: the autoresponder is on and its subject or body uses this field's token. See [Delete a field the autoresponder uses](#delete-a-field-the-autoresponder-uses). |
| the autoresponder uses [field:email], and only the form's first email field is filled in there: … | Shown when a change would put another email field before the one the confirmation names: adding, retyping, renaming or dragging a field. See [Answers the autoresponder may repeat](#answers-the-autoresponder-may-repeat). |
| the autoresponder uses [field:topic], and never repeats this type of field: … | Shown when you change a field's **Type**: the autoresponder is on and uses this field's token, and it doesn't repeat answers of the new type. See [Answers the autoresponder may repeat](#answers-the-autoresponder-may-repeat). |

An error that belongs to no input in the panel, such as a permission error,
shows as a message at the corner of the screen instead. A refused change to
a field says *You don't have permission to edit form fields.*, and a refused
change to the form's own settings in the builder (its **General**,
**Notifications**, **Confirmations** or **Embed** tab) *You don't have
permission to change this form.* When one save is refused for several
reasons, the message gives each as its own sentence, one after another.

## Show or hide a field based on an earlier answer

A field can be asked only when an earlier answer calls for it: **Tell us
more** only when **Topic** is *Other*, a company name only when **I'm
writing as** is *a business*. The visitor sees the field appear and
disappear as they answer. A field its condition hides is not required, and
whatever was sent for it is dropped on the server, whatever the browser did
(#2262).

You need the **admin** role: the Forms pages are admin-only.

1. Open **Forms** (`/editor/forms`) and click the form's name. On the
   preview, check that the field whose answer decides comes **above** the
   field you want to show or hide. A condition can use only the answers to
   fields before it, so drag the deciding field up first if it is below
   ([Reorder fields and copy a field](#reorder-fields-and-copy-a-field)).
2. Click the field you want to show or hide. **Field settings** ends with a
   **Conditional logic** section. On the form's first field it says
   *Conditions use the answers to earlier fields. Add a field above this one
   first.* A **Hidden field** has no such section, because the visitor never
   sees it. On any later field the section also says *Anyone can read these
   values in the page's source, so never test for a secret.* (see **Values
   are public** under [How a condition is applied](#how-a-condition-is-applied)).
3. Click **Add a condition**. One row appears and is saved straight away,
   testing the first field of the form with **is** and, as its value, that
   field's first option (a dropdown, radio buttons or a checkbox group),
   **Checked** (a checkbox) or nothing. The section says **Saved.**, and the
   field on the preview now shows **Shown when…** under its machine name.
4. Set the row. **Action** is **Show this field** or **Hide this field**.
   The row's first menu lists only the fields above this one, by label. The
   second is the test, offered only where it fits the type of the field it
   tests:

   | Test | Fields it can test |
   | --- | --- |
   | **is**, **is not**, **is empty**, **is not empty** | every type |
   | **contains**, **doesn't contain** | single line text, paragraph text, email, phone, web address, dropdown, radio buttons, checkbox group, hidden field |
   | **is greater than**, **is less than** | number, number (range), rating, date |

   The value is a menu of the options for a dropdown, radio buttons or a
   checkbox group tested with **is** or **is not**, **Checked** or
   **Unchecked** for a checkbox, the matching picker for a date, a time or
   a date and time, and free text otherwise. A time or a date and time can't
   be tested with **is greater than** or **is less than**. **is empty** and **is not empty** take no value. A checkbox
   group **is** an option when that box is among the ones ticked. Every
   change saves as you make it, and the section says **Saved.**
5. For more than one test, click **Add another** and set the new row, then
   choose **When**: **all of these match** or **any of these match**. The
   **×** at the end of a row removes it. **Remove condition** removes the
   whole condition, and the field is always shown again.
6. Click **Preview** in the builder's header (or open the form's page) to
   try it. The builder's own preview always shows every field; the public
   form shows the field only while the condition holds.

For example, a contact form with a **Topic** dropdown (`Sales`, `Support`,
`Other`) and, below it, a required **Details** single-line text field, with
this condition on **Details**: **Show this field**, **Topic** **is**
`Other`. Details is stored with:

```json
{"action": "show", "rule": {"field": "topic", "op": "eq", "value": "Other"}}
```

A condition with one row is stored as that one test; with several, as
`{"all": [...]}` or `{"any": [...]}`. A visitor who picks `Sales` never sees
Details and can send the form without it; the entry holds
`{"topic": "Sales"}`. One who picks `Other` is asked for Details, and it is
required.

### How a condition is applied

The browser and the server apply the same rules, held to the same test
cases (`test/support/fixtures/form_visibility_cases.json`, and
`conditions_cases.json` for the tests themselves):

- **In form order, earlier fields only.** A condition can name only fields
  above its own, so no chain of conditions can loop. Saving is refused
  otherwise.
- **A hidden field has no answer.** A later condition that tests a hidden
  field sees it as empty, whatever the visitor typed before it was hidden.
  That is what lets conditions chain: hide **Topic**, and a field shown when
  Topic is `Other` hides too.
- **Hidden means not asked.** A hidden field is never required, and the
  value sent for it is not stored, not shown to the spam checks, not in the
  notification email and not in the `form.submitted` webhook. Its
  `[field:<name>]` token in the autoresponder is blank. The server works this
  out again from what was sent, so a visitor who un-hides a field in their
  browser, or a script posting straight to the form, gets nothing stored for
  a field its condition hides.
- **A condition Kiln can't apply leaves its field shown**, with its own
  **Required**: one that names a field that is gone or no longer above it
  (left by an older release, or written outside the builder), or one a newer
  release wrote with an action this release does not know. The preview
  marks such a field **Condition can't apply: the field is always shown**.
  For a field that
  is gone or below, its **Conditional logic** section says *This condition
  names a field that isn't before this one any more, so the field is always
  shown.*; for an action this release doesn't know, *This condition was set
  up outside the builder and can't be edited here.* Click **Remove
  condition** and add it again.
- **A test on an option that's gone is flagged, not changed.** Editing a
  dropdown's, radio buttons' or checkbox group's **Options — one per line**
  always saves, even when a later field's condition tests an option you
  removed or retyped (retyping `Other` as `Something else` is a remove and
  an add). The stored condition is left as it was, so it now tests a value
  no visitor can pick: **is** `Other` never holds and **is not** `Other`
  always holds, and so do **contains** and **doesn't contain** `Other` when
  no remaining option contains the text. The builder flags each of these
  the same way, in three places:
  - after the save, under **Field settings** of the field you edited: *The
    conditions of “Details” test “Other”, which this field no longer
    offers.* Each save of the options works this out again, so typing
    `Other` back takes the line away;
  - on the preview, the field with the condition shows **Condition tests an
    option that's gone** in place of **Shown when…** (or **Hidden when…**);
  - in that field's **Conditional logic**: *“Topic” no longer has the option
    “Other”, so this test can't match it. Choose another value or remove the
    test.* The row's value menu keeps the old value selected, shown as
    **Other (removed)**, so changing another part of the row doesn't
    quietly swap in the first option.

  The check compares values the way the public form does. **is**, **is
  not** and `in` match an option exactly, apart from spaces at either end
  (`other` does not match `Other`); **contains** and **doesn't contain**,
  and `starts_with` and `ends_with` from code, ignore case, so **contains**
  `oth` still matches `Other` and is not flagged. A condition that can't
  apply at all gets only the badge above, not this one.
- **One level in the builder.** A condition written outside the builder (from
  code) can also use `in` (one of a list), `starts_with` and `ends_with`,
  and nest `all` and `any` up to 3 levels and 10 parts (tests and groups
  together). The builder shows
  such a condition as *This condition was set up outside the builder and
  can't be edited here.*, applies it, and offers only **Remove condition**.
- **Values are public.** The values a condition compares with are in the
  public page's HTML and in `GET /api/forms/<slug>`, so anyone can read them.
  Never put a secret in one, such as a discount code the visitor has to
  type to reveal a field. The **Conditional logic** section says so too.

The condition has its own **Action** rather than reusing the `visible_when`
rule of custom fields, because the rule engine has no "not": a hide rule
stored as a negated show rule could not be read back as the rule the admin
wrote.

### Rename, reorder or delete a field a condition uses

Conditions follow the form's fields:

- **Rename** a field and every condition that tests it is rewritten to the
  new machine name in the same save. The panel says *Conditions on “Details”
  now use subject.* (with the fields' labels and the new name).
- **Drag** a field below one whose condition tests it, or a field with a
  condition above the field it tests, and nothing is moved: *Couldn't save
  the new order, so nothing was moved: “Details” is shown based on “Topic”,
  which would come after it: conditions can only use earlier answers*.
- **Delete** a field a condition tests and the field stays, with *is used in
  the conditions of “Details”: remove those conditions first*. Remove the
  condition on Details (or change its row to test another field), then
  delete.
- **Change the type** of a field a condition tests, to one that test doesn't
  fit (a text field tested with **contains** made a number), and **Type** is
  refused until you change the condition.
- **Change a field's type to Hidden field** and its own condition goes with
  the change.
- **Duplicate the form** and each condition is copied, naming the copy's
  fields, renamed `website_2` or `locale_2` included
  ([Duplicate a form](#duplicate-a-form)). A condition the copy couldn't
  apply, such as one naming a field that isn't copied, is left off: the
  original shows that field always anyway.

### Without JavaScript, and in previews

The public form is drawn by the server, and a small script then shows and
hides its fields. Until that script runs, or when the browser runs no
script:

- every field is shown;
- a field with a condition says *Depends on an earlier answer; leave it
  blank if it doesn't apply.* under it, and is never required by the
  browser. The server still requires it when its condition shows it, and
  still drops its value when its condition hides it, so a refused
  submission comes back saying which field is missing.

Once the script runs it hides that note, hides each field its condition
hides and disables its inputs (so they are neither checked nor sent), and
restores **Required** on a shown field. Content previews in the editor show
every field, as without a script, because a LiveView page update would
undo what the script sets.

The script is `/assets/js/challenge_static.js`, the one an embedded form
already loads for its human-verification widget. Only a form with a
condition, or one split into steps
([Split a form into steps](#split-a-form-into-steps)), loads it, from inside
the form, as an external module (about 14 KB minified, 5 KB gzipped), on
its own page, in a form block and in the embed alike. Pages without such a
form, and `public.js`, are unchanged, and a form with no condition and no
steps renders exactly as before. A theme stylesheet can
style the parts it adds: the form carries `data-kiln-enhance`, each field's
wrapper `data-kiln-field` (its machine name), a conditional one
`data-kiln-condition`, and the note the class `kiln-form-condition-hint`.

### Headless front ends

`GET /api/forms/<slug>` gives each field a `condition`: `null`, or
`{"action": "show" | "hide", "rule": ...}` as above. It is `null` for a
condition the server can't apply, so the field is always shown there too.
Evaluate the fields in order, and treat a hidden field as having no value
for the conditions after it. A front end that doesn't evaluate conditions
keeps working: a value it sends for a field the condition hides is dropped,
not refused, and the answer is still `{"ok": true}`, with the dropped fields
listed under `discarded`. See
[Embeddable forms](api.md#embeddable-forms) for the shapes.

### Before you upgrade or roll back

v1.14.0 adds one nullable column, `form_fields.condition`, and nothing
is backfilled: every existing form works as before.

- **Add conditions only once every node runs v1.14.0.** An older node
  ignores conditions: it shows every field and requires each field marked
  **Required**. During a rolling deploy, a page drawn by a new node can be
  submitted to an old one, which refuses the submission because a required
  field the condition hid was left blank.
- **Before rolling back, look at the conditional fields that are
  required.** After a rollback every conditional field is shown, and a
  required one is required of every visitor again, whatever they answered
  before it. Untick **Required** on those fields first if that would block
  visitors who shouldn't be asked. The stored conditions are kept, and apply
  again once you upgrade.

### Condition errors you can see

The messages under **Conditional logic**, and the ones the builder shows
for a change elsewhere that a condition stops:

| Message | Meaning |
| --- | --- |
| names “Topic”, which comes after this field: conditions can only use earlier answers | The condition tests a field below this one. Drag that field above this one, or test another field. |
| names "topic", which is not a field on this form | The condition names a machine name the form doesn't have. Seen only for a condition written outside the builder. |
| can't depend on the field itself | The condition tests the field it is on. |
| can't test “Topic” with gt | That test doesn't fit the type of the field it tests (see the table in step 4). |
| a hidden field can't have a condition | A **Hidden field** is never seen, so it takes no condition. The builder removes the condition when you change a field's type to hidden. |
| is not a valid condition: … | The condition's shape is wrong, for example *has more than 10 conditions* or *nests more than 3 levels*. Seen only for a condition written outside the builder. |
| each value must be at most 1000 characters | A value in the condition is longer than 1,000 characters. |
| would depend on itself through other conditions | A chain of conditions would loop. The earlier-fields rule already prevents this; the check is a second line of defence. |
| is used in the conditions of “Details”: remove those conditions first | Shown when you delete the field: another field's condition tests it. Also refused when moving the field to another form. |
| the conditions of “Details” test this field in a way this type can't answer: change those conditions first | Shown under **Type**: the new type doesn't fit a test another field's condition makes on this one. |
| “Details” is shown based on “Topic”, which would come after it: conditions can only use earlier answers | A new order, or a new machine name that sorts a field differently at the same position, would put a field above the one its condition tests. When you drag, it follows *Couldn't save the new order, so nothing was moved:*. |
| its condition already names this field | A rename would give the field the machine name its own condition tests. |
| has a condition: remove it before moving the field to another form | Moving a field to another form (changing its `form_id`, which the builder does not offer) while it has a condition, which names fields of the form it is leaving. |

## Split a form into steps

A long form is easier to finish a few questions at a time: contact details
first, then the request, then anything else. A **page break** splits a form
into steps. The visitor answers one step, clicks **Next**, and sends the
whole form once, at the end. Nothing is stored until then (#2266).

You need the **admin** role: the Forms pages are admin-only.

1. Open **Forms** (`/editor/forms`) and click the form's name. The builder
   opens on its **Fields** tab.
2. Under the palette's field types, click **Add page break** (*Splits the
   form into steps, answered one at a time.*). A divider appears at the end
   of the preview: a dashed line with a **Page break** badge and the title
   *New step*, and its settings open in **Field settings**. Kiln names it
   `step_1` (the next is `step_2`, and so on); the name is not shown, and no
   field can take it while the page break has it.
3. Drag the divider by its arrows (labeled **Reorder page break** and its
   title) to the field the new step should start with, and drop it above
   that field. The fields after a page break, up to the next one, are one
   step. The fields above the first page break are the first step.
4. In **Field settings**, type the step's **Step title** (such as *About
   you*) and, if you like, a **Step description** (such as *So we know who
   to reply to.*). They save as you type, like a field's settings, and the
   divider on the preview shows them. A page break has no machine name,
   type, **Required**, options or condition to set.
5. Repeat for each step you want. To remove a step, click the divider's
   trash icon and confirm *Delete this page break? Its fields join the step
   before.* Only the page break is deleted. A page break has no copy icon:
   add a new one instead.
6. Click **Preview** in the builder's header (shown while the form is
   active) to try the form on its own page. The builder's own preview always
   shows every field, with the page breaks as dividers.

For example, a form with **Email**, then a page break titled *About you*
(description *Who you are*) and a required **Name**, then a page break
titled *Anything else* and a **Note**, has three steps. The first is headed
**Step 1**, because no page break titles it; the others are headed **About
you** and **Anything else**. An entry holds
`{"email": "a@example.com", "name": "Ada"}`, with nothing for the page
breaks.

How Kiln turns page breaks into steps:

- **A step with nothing to see is left out.** A page break at the very start
  titles the first step instead of adding an empty one. A page break at the
  end, or right after another, adds nothing.
- **A step holding only hidden fields joins the step before it.** A
  **Hidden field** is never seen, so a step of nothing else would be a blank
  page; its fields are sent with the step before (or the next one, at the
  start of the form).
- **One step is no step.** When the page breaks leave a single step, for
  example one page break at the end, or one at the very start, the form is
  drawn exactly as it is without them: no **Next**, no heading. A page break
  at the very start then titles nothing on the public form, though the
  title is still in the headless schema's `steps`.
- **A field and a page break can't be turned into each other.** The builder
  offers no **Page break** type, and a page break's settings have no
  **Type**. Changing the type from code (`KilnCMS.CMS.update_form_field/3`)
  is refused, because the field's stored answers and its autoresponder
  token would be lost with nothing to say so. Add a page break, and delete
  the field if you no longer need it.

### What a visitor sees on a form with steps

The public form shows the first step, headed by its title and description,
with **Next** below it and a line above it saying *Step 1 of 3*. On later
steps a **Back** button appears too. **Next** checks the step's answers in
the browser first, and stays on the step, pointing at the first problem,
while one is missing or not valid. Moving to another step puts the keyboard
focus on its heading, and screen readers announce the new *Step 2 of 3*.
Pressing Enter in a field of an earlier step moves to the next step instead
of sending the form. The last step shows the human-verification check, when
the form asks for one, and the **Submit** button.

The form on its own page, in a form block and in the embed are the same:
an embedded form's frame resizes as the visitor moves between steps.

**Without JavaScript every step shows**, one after another, each headed by
its title, with no **Back**, **Next** or step count, and the **Submit**
button after the last step. The visitor fills in the whole form and sends it
once, as on a form without page breaks. Content previews in the editor show
the form this way too, because a LiveView page update would undo what the
script sets.

**When the server refuses a submission**, the form comes back with its
error summary at the top, as any form does
([Errors you can see](#errors-you-can-see) has the builder's own messages).
The form opens on the first step holding a field with an error, so the
visitor sees what to fix, and a link in the summary opens the step of the
field it names. An error that belongs to no field, such as a failed
human-verification check, opens the last step, where the **Submit** button
is.

A theme stylesheet can style the parts a form with steps adds: the form
carries `data-kiln-steps`, each step is a `fieldset.kiln-form-step` with
`data-kiln-step` (its index from 0), the step count is
`.kiln-form-step-progress` and the **Back**/**Next** bar
`.kiln-form-step-nav`.

### Conditions, entries and emails on a form with steps

A page break asks nothing, so everything that reads a form's answers skips
it:

- **Conditions still apply, across steps.** A field's condition can test any
  field above it, in its own step or an earlier one, exactly as on one page
  ([Show or hide a field based on an earlier answer](#show-or-hide-a-field-based-on-an-earlier-answer)).
  When every field of a step is hidden by its condition, the visitor skips
  that step, and the step count leaves it out.
- **A page break can't be named by a condition, and takes none.** The
  builder never lists a page break among the fields a condition can test.
  Reordering page breaks never breaks a condition.
- **Entries, the CSV export and emails have no page break in them.** The
  **Entries** tab and the CSV export have no column for a page break, the
  notification email and the `form.submitted` webhook carry only answers,
  and the autoresponder has no `[field:step_1]` token: a **Confirmations**
  template that uses one is refused, as for any name that isn't a field. A
  value sent under a page break's name is ignored.
- **Limits count the whole form.** **Maximum entries per email address**
  finds the email field in whichever step it is.
- **Duplicating the form keeps its page breaks** in the same places, with
  their titles and descriptions ([Duplicate a form](#duplicate-a-form)).

### Steps in the headless schema

`GET /api/forms/<slug>` lists the page breaks' grouping in a top-level
`steps`, one `{"title", "description", "fields"}` per step, where `fields`
names the step's fields. Its `fields` never lists a page break. A form with
no page break is one step, and a closed form has `"steps": []`. A front end
may show one step at a time, but it submits every answer once, at the end.
See [Embeddable forms](api.md#embeddable-forms) for the shape.

### Before you upgrade or roll back form steps

Page breaks need no migration: a page break is a form field row with the
type `page_break`. A form without page breaks works and renders as before.

- **Add page breaks only once every node runs this release.** A node on
  v1.14.0 to v1.15.x doesn't know the type: it skips the page break, as it
  skips any type a newer release adds, and shows the form on one page. The
  form still works there, and every answer is kept. Releases before v1.14.0
  fail to load a form with a field type they don't know
  ([Field types](#field-types)), so delete the page breaks before rolling
  back that far.
- **Rolling back to v1.14.0 or later is safe.** The page breaks are kept,
  each form shows on one page, and the steps come back once you upgrade
  again. The builder of an older release doesn't show the page breaks, and
  their machine names (`step_1`, …) stay taken.

### Page break errors you can see

The builder only offers a page break's title and description, so most of
these come from a change made from code, such as an overlay or seed calling
`KilnCMS.CMS.create_form_field/2` or `KilnCMS.CMS.update_form_field/3`
(form fields have no JSON:API, GraphQL or MCP endpoint):

| Message | Meaning |
| --- | --- |
| a field and a page break can't be changed into each other | A field was given the type `page_break`, or a page break another type. Add a page break, or a field, instead. |
| a page break can't be required | A page break asks nothing, so it can't be **Required**. |
| a page break has no options | A page break was given options. |
| a page break has no placeholder | A page break was given a placeholder. |
| a page break has no default value | A page break was given a default value. |
| a page break has no range | A page break was given a minimum, maximum or step. |
| a page break can't have a condition | A page break was given a condition. A step whose fields are all hidden is skipped anyway. |
| names “About you”, which is a page break: conditions can only use answers | A condition tests a page break. Test a field instead. |

An empty **Step title** is refused like an empty field label, with the
reason under the input.

## Take a file on a form

A **File upload** field lets a visitor send one file with a form (#2263): a
CV with an application, a photo with a report. The file is checked, scanned
for malware, cleaned of its metadata where Kiln can
([What is cleaned and what is not](#what-is-cleaned-and-what-is-not)) and
kept in private storage. Only an admin of the site can download it, from
the form's **Entries** tab. You need the **admin** role to build the form.

Files are taken on Kiln's own HTML form only: on a page, at `/forms/<slug>`
and in the embed. The JSON route, `POST /api/forms/<slug>`, takes none (see
[File fields over the API](#file-fields-over-the-api)).

### What the server needs first

A form takes files only while all four of these hold. An operator sets up
the first three for the site; the fourth is the form's own, and an admin
turns it on. The builder tells you which one is missing.

| Needed | How |
| --- | --- |
| A malware scanner | ClamAV's daemon, named by `CLAMAV_HOST` or `CLAMAV_SOCKET` ([Malware scanner](environment-variables.md#malware-scanner-clamav-2263)). The Compose files have an `antivirus` profile for it ([Deploy](deploy.md)). |
| `qpdf` 11.10 or newer | It removes a PDF's metadata. The official image has it ([System requirements](system-requirements.md)). |
| Private storage | Local storage always has it. On S3, set `S3_PRIVATE_BUCKET`; a site that uses its own bucket needs a private bucket of its own. |
| A human check on the form | A human-verification provider, the operator's (`CHALLENGE_PROVIDER`, `CHALLENGE_SITE_KEY` and a secret) or [the site's own keys](human-verification.md#a-sites-own-keys), and the form's **Ask visitors to complete a human-verification check** box ticked ([Ask for a check on a form](human-verification.md#ask-for-a-check-on-a-form)). |

The check is needed because a file is read only from a visitor who passed
it: scanning and storing a file costs the server far more than storing
text, so a form that isn't held to a check takes no file at all, and a
script gets nothing scanned or stored.

After setting them up, open **Security posture**: the
[Malware scanner](security-posture.md#malware-scanner) line says whether the
scanner answers and how old its signatures are, and the
[File uploads on forms](security-posture.md#file-uploads-on-forms) line says
whether every form with a file field asks for a check.

### Add a file upload field

1. Open the form in the builder (`/editor/forms`, then the form's name).
2. In the **Add a field** palette, click **File upload**. A field labeled
   *File upload* appears on the canvas, drawn as a file input with the line
   *One file: PDF, Word, Excel, PowerPoint or an image. Up to 5 MB per file,
   and 8 MB for all the files of this form.*
3. Click the field. In its settings, change the **Label** (for example
   *Your CV*), add help text, and tick **Required** if every visitor must
   send a file. A file field has no placeholder, default value, options or
   range, so the panel doesn't offer them.
4. Read the notes under **Required**. They say what the field takes and
   what happens to a file (see [What is cleaned and what is not](#what-is-cleaned-and-what-is-not)).
   When the form can't take files, a warning above them says why (see
   [When the site cannot take files](#when-the-site-cannot-take-files)).
5. Turn on human verification for the form: on the **General** tab, tick
   **Ask visitors to complete a human-verification check** and click
   **Save**. Until you do, the field carries the warning *File uploads are
   off: file uploads need a human check on this form.*, on the canvas and
   in its settings. The form saves either way, but it takes no file: the
   field is not shown to visitors, or, if it is **Required**, the form is
   closed. The warning goes when the save puts the check on. If the box is
   greyed out, the line under it says what is missing
   ([Ask for a check on a form](human-verification.md#ask-for-a-check-on-a-form)).

Things the builder won't do:

- **Change the type.** A file upload can't be changed into another kind of
  field, nor another kind into a file upload: the **Type** list of a file
  field holds only *File upload*, and the other fields' lists leave it out.
  Answers already stored for one kind mean nothing as the other. Delete the
  field and add a new one instead.
- **Test anything but whether a file was chosen.** A later field's
  condition can test a file field for *is empty* or *is not empty* only
  (see [Show or hide a field based on an earlier answer](#show-or-hide-a-field-based-on-an-earlier-answer)).
  The file field can have a condition of its own, like any field.
- **Take several files in one field.** Add one field per file. All the
  files of one submission share the 8 MB limit.

### What visitors see on a form with a file field

The field is a file input that offers the accepted types, with the limits
under it. A visitor chooses one file and sends the form as usual.

When a file is refused, nothing is stored and the form comes back with the
visitor's other answers, the reason against the field, and *Choose your file
again: it was not kept.* under every file input (a browser never keeps a
chosen file). In a browser with JavaScript a file over 5 MB, or files over
8 MB together, are refused before anything is uploaded, with the same
sentences.

| The visitor reads | Meaning |
| --- | --- |
| This file is too large: 5 MB at most. | The file is over 5 MB. |
| The files are too large together: 8 MB at most for the whole form. | Each file is within 5 MB, but together they are over 8 MB. |
| A page headed **The files are too large**: *Your form was not sent. All its files together can be 8 MB at most. Go back, choose smaller files and send it again.* | The request was over 8 MB of files and the server stopped reading it (HTTP 413), so there is no form to draw. Mostly seen without JavaScript. |
| This file is empty. | The file has no bytes. |
| Choose one file only. | Several files were sent for one field. |
| Choose a file. | Something that isn't a file was sent for the field. Seen only from a script. |
| This kind of file isn't accepted. Send a PDF, a Word, Excel or PowerPoint file, or an image. | The file's content is none of the accepted types, whatever its name says. That includes the old `.doc`, `.xls` and `.ppt`. |
| This file has macros, which aren't accepted. Save it without macros and try again. | An Office file with macros. |
| This file is protected by a password or restricted. Remove the protection and try again. | An encrypted Office file or PDF, or a PDF that limits what may be done with it. |
| This file couldn't be accepted. It may be damaged or unsafe. | The scanner refused it, or its metadata could not be removed. The two read the same on purpose: the answer doesn't say what the scanner knows. |
| This couldn't be checked right now. Try again in a few minutes. | The scanner didn't answer or was busy, the file could not be stored, or the human check's provider could not be asked. The form stays open. |
| Too many files were sent recently. Try again in a few minutes. | A byte budget is spent (see [File limits](#file-limits)). |
| The human-verification check didn't pass. Complete it again, then send the form. | A submission with a file must pass the form's check. Without a file, such a submission would be held in Spam; with one, it is refused. |
| Files can't be taken right now. Send the form without the file. | The form stopped taking files after the page was drawn (see [When the site cannot take files](#when-the-site-cannot-take-files)). |

### Download a file from an entry

1. Open the form in the builder and click **Entries**.
2. Find the entry. The file field's value is the file's name, with a paper
   clip: a link.
3. Click it. The browser saves the file under that name. It is never opened
   in the page and has no preview: a stranger sent it.

The link is drawn for an admin of the site only, and the address behind it,
`/editor/forms/<form id>/entries/<entry id>/files/<file id>`, answers 404 to
everyone else, an editor included. Where the file's row can't be read, the
name is plain text. The address needs your session: it can't be passed on
as a link, and there are no signed links.

Each download is written to the site's security log as *Form entry file
downloaded* (`form_file_downloaded`): who, from where, and the ids of the
form, the entry and the file. Never the file's name, which can be a
person's ([Security events](security-events.md)).

An entry keeps its file when the field is deleted or renamed afterwards: the
file is then listed under *From a renamed or removed field*, or under *Files
sent under a field name this entry no longer has*, still as a link.

A clean scan is not a promise. Signatures lag behind new malware, and a
clean document can still link to a phishing page. Open a stranger's file
with the care you would give an email attachment.

### Where the file name goes

The entry's `data` holds the file's name under the field's machine name,
with any folder path and control characters removed. Everything that shows
or sends an entry carries that name and nothing more:

- the notification email, when it holds the answers;
- the `form.submitted` webhook: `"cv": "Jane Doe.pdf"`;
- the entries CSV (**Export CSV**).

The autoresponder doesn't carry it: a visitor chooses a file's name, so the
file field has no token
([Answers the autoresponder may repeat](#answers-the-autoresponder-may-repeat)).

None of them attaches the file or links to it. The only way to the file is
the **Entries** tab. [Duplicating a form](#duplicate-a-form) copies the file
field and no files.

The file is deleted with its entry, however the entry goes: by hand, the
spam prune, [retention](#delete-old-entries-automatically),
[erasure by email address](#erase-entries-by-email-address) or deleting the
form. A job queued by the deletion removes it within about a minute, and an
hourly job (`KILN_FORM_FILE_SWEEP_CRON`) removes what is left. When a store
can't be reached for three files in a row, or refuses three deletes in a
row, that job leaves the store alone for the rest of its run and tries
again at the next.
[Data flows](data-flows.md) has what is kept and for how long.

### File limits

| Limit | Value |
| --- | --- |
| Files per field | 1 |
| One file | 5 MB (5,000,000 bytes), by its real size |
| All the files of one submission | 8 MB. It is also the most the server reads of one request's files before it answers 413 |
| Types | PDF (`.pdf`), Word (`.docx`), Excel (`.xlsx`), PowerPoint (`.pptx`), JPEG (`.jpg`, `.jpeg`), PNG, GIF and WebP, told by the file's first bytes and never by its name or what the browser said |
| Bytes from one address | 40 MB a minute, across all forms |
| Bytes to one form | 2 GB in ten minutes, whoever sends them |

The last two are budgets in bytes, on top of the 20 submissions a minute an
address may send ([Abuse protection](#abuse-protection)). Only a submission
that passed the human check is charged to them. They are counted on
each node, so a cluster admits that much per node. A file that is too large
or of no accepted type is never charged to them. None of these limits is a
setting of the form. The two budgets can be changed in an overlay's config,
like the other rate limits:
`config :kiln_cms, KilnCMSWeb.RateLimit, limits: %{form_upload_bytes: {80_000_000, :timer.minutes(1)}}`.

A file costs the server a scan, so nothing reads one until every cheaper
check has passed. In order:

1. The form is open, and the honeypot is empty.
2. Every other field is valid, and each file is one file, not empty, within
   5 MB and of an accepted type by its first bytes; together they are within
   8 MB.
3. The human check is passed. A form that takes files always has one: see
   [When the site cannot take files](#when-the-site-cannot-take-files).
4. The form is not already full ([Maximum entries](#how-maximum-entries-counts)).
5. The byte budgets have room.
6. Every file is checked, scanned and cleaned. Only when all of them pass is
   the first one stored.
7. The entry is stored with its files attached, together. If the entry is
   refused at that point (the form filled up meanwhile, say), its files are
   given up and deleted about a minute later.

### What is cleaned and what is not

| File | What happens |
| --- | --- |
| JPEG, PNG, GIF, WebP | EXIF, GPS and other metadata is removed. |
| PDF | Metadata is removed. **A signed PDF loses its signature**, because removing the metadata rewrites the file. A PDF protected by a password, or restricted, is refused. |
| Word, Excel, PowerPoint | Refused with macros, when encrypted, and in the old `.doc`, `.xls` and `.ppt` formats. **Author and company names inside the file are kept**: Kiln has nothing that removes them. Tell visitors if that matters for your form. |

A PDF or an image is scanned as it arrived, before anything else opens it,
and every file is scanned in the form it is stored in. If the scanner
doesn't answer, the file is refused, never let through.

The builder says the same under the field's **Required** box: *A signed PDF
loses its signature: its metadata is removed.* and *Word, Excel and
PowerPoint files keep their author and company names.*

### When the site cannot take files

Uploads are off for every form of a site while the site has no malware
scanner, no usable `qpdf`, or no private storage. They are off for one form
while that form is not held to a human check a visitor can complete: its
**Ask visitors to complete a human-verification check** box is not ticked,
the operator has turned the check off for forms (`CHALLENGE_FORMS=false` or
`KILN_CHALLENGE_DISABLED=1`), a site admin has turned it off for the site,
no provider is set up for the site, or the site's own verification settings
leave no widget to draw (its provider is gone, or the settings can't be
read: [When the settings cannot be used](human-verification.md#when-the-settings-cannot-be-used)).
A file is read only after a passed check, so where there is no check to
pass, no file is taken. Either way:

- **A form with a required file field is closed.** In place of its fields,
  and after a submission, visitors read *This form can't take files right
  now, so it is closed. Try again later.* The form's own
  [Message while closed](#say-why-a-form-is-closed) is not used here: you
  wrote that for a form you closed. The text doesn't say what is missing. A
  file field that is required only when its condition shows it closes the
  form too.
- **An optional file field is not drawn**, and the rest of the form works.
  A file sent for it anyway, from a page drawn earlier or by a script, is
  refused with *Files can't be taken right now. Send the form without the
  file.*, so no visitor believes a file arrived that didn't. The file is
  not read: it reaches neither the scanner nor the store, and is not
  charged to a byte budget.
- **The builder says why**, on the field in the canvas and in its settings:

  | The builder says | What to do |
  | --- | --- |
  | File uploads are off: no malware scanner is set up. | Set `CLAMAV_HOST` or `CLAMAV_SOCKET`. |
  | File uploads are off: the server can't clean PDFs (qpdf is missing or too old). | Install `qpdf` 11.10 or newer on the server. |
  | File uploads are off: the site's storage has no private area. | Set `S3_PRIVATE_BUCKET`, or give the site's own bucket a private one. |
  | File uploads are off: file uploads need a human check on this form. | On the form's **General** tab, tick **Ask visitors to complete a human-verification check** and click **Save**. If the box is ticked already, or greyed out, the line under it says why the check can't be used ([Ask for a check on a form](human-verification.md#ask-for-a-check-on-a-form)). |

  Each is followed by *While they are off, a form with a required file field
  is closed, and an optional file field is not shown.* The builder shows
  one reason at a time, the site's first: fix it and the next one, if any,
  appears. The form saves whatever the warning says.

A scanner that is set up but doesn't answer does **not** turn uploads off:
the form stays open, and each submission with a file hears *This couldn't be
checked right now. Try again in a few minutes.* The **Security posture**
page shows that as *The malware scanner doesn't answer, so every file would
be refused.* A human check whose provider is down does not turn them off
either: a submission with a file hears the same sentence.

The **Security posture** page counts the forms this leaves without files,
under [File uploads on forms](security-posture.md#file-uploads-on-forms).

A delivered page may be served from a cache for up to six minutes, so a
page can show a file field just after uploads went off, or a closed form
just after they came back. The submission decides each time.

### File fields over the API

`POST /api/forms/<slug>` never takes a file, whatever the body's type.

- `GET /api/forms/<slug>` lists a file field with `"type": "file"`,
  `"supported": false`, `"accept"` (the extensions, as an `<input accept>`
  value) and `"max_bytes"`. Every other field reads `"supported": true`,
  and `null` for the other two.
- A form with a **required** file field can't be submitted through the API:

  ```json
  {
    "ok": false,
    "code": "file_upload_unsupported",
    "errors": {"form": "has a required file upload, which can't be sent through the API"}
  }
  ```

  The status is `422`. Send the visitor to the form's own page instead
  ([Share a form at its own address](#share-a-form-at-its-own-address)).
- A form with an **optional** file field is taken without it. Anything sent
  under the field's name (a file in a multipart body, text, a list, a map)
  is refused on that field with `can't be sent through the API`.
- While the form can't take files
  ([When the site cannot take files](#when-the-site-cannot-take-files),
  which includes a form with no human check), a form with a required file
  field reads `"accepting": false` in the schema, with Kiln's text as its
  `closed_message`
  ([Closed forms over the API](#closed-forms-over-the-api)). A submission
  to it still answers `file_upload_unsupported`, as above: the API could
  not have sent the file either way.

[Embeddable forms](api.md#embeddable-forms) has the full shapes.

### Before you upgrade or roll back file fields

A file field needs no migration of its own: it is a form field row with the
type `file`. Forms without one work and render as before.

- **Add file fields only once every node runs this release.** A node on
  v1.14.0 to v1.18.x doesn't know the type and skips the field, as it skips
  any type a newer release adds: a page it draws has no file input, and a
  submission it takes stores no file, even when the field is **Required**.
  The builder repeats this under the field.
- **Before rolling back, switch off the forms that need a file.** The older
  release shows them without the file field and takes entries without the
  file. Files already stored stay in private storage; the older release
  neither offers nor deletes them. After you upgrade again the links are
  back, and the hourly job deletes the files of entries that were deleted
  meanwhile.

### File field errors you can see

The builder doesn't offer these settings for a file field, so the messages
come from a change made from code, such as an overlay or seed calling
`KilnCMS.CMS.create_form_field/2` or `KilnCMS.CMS.update_form_field/3`:

| Message | Meaning |
| --- | --- |
| a file upload and another kind of field can't be changed into each other | A field was given the type `file`, or a file field another type. |
| a file upload has no options | A file field was given options. |
| a file upload has no placeholder | A file field was given a placeholder. |
| a file upload has no default value | A file field was given a default value. |
| a file upload has no range | A file field was given a minimum, maximum or step. |
| can't test “Your CV” with eq | A condition tests a file field with anything but *is empty* or *is not empty*. |

## Choose what the notification contains

A form with a **Notify email** mails that address about each submission. The
mail can hold the submitted answers, or only a link to the form's entries in
Kiln (#3826). Email passes through servers Kiln doesn't control, so for a form
that collects health or other sensitive data, send only the link. You need the
**admin** role.

1. Open **Forms** (`/editor/forms`), click the form's name, then the
   **Notifications** tab.
2. Check **Notify email**. The person who reads that mailbox must be an
   administrator of this site to open the link
   ([Who can open the link](#who-can-open-the-link)).
3. Under **What the email contains**, choose one:

   | Choice | What is mailed |
   |---|---|
   | **This installation's default (…)** | Whatever the brackets say. It is **the submitted answers**, unless the operator set `KILN_CRYPTO_PROFILE=pq_required`; then it is **only a link to the form's entries**. New forms, and forms made before this setting existed, use it. |
   | **The submitted answers** | The form's name and every answer, whatever the installation's default is. |
   | **Only a link to the form's entries in Kiln** | No answers, whatever the installation's default is. |

4. Click **Save**. The message *Saved.* appears.

The choice is read when a mail is sent, not when the visitor submits. It
applies to the next submission, and also to mail still waiting or retrying.

With only a link, the mail looks like this:

```text
Subject: New form submission on Northside Clinic

Northside Clinic received a new form submission.

View it in Kiln

The answers are not in this email. To read them, sign in as an administrator of the site.
```

**View it in Kiln** opens the form's **Entries** tab. Someone who is signed
out signs in first, and then lands there.

**What it leaves out.** The answers, the names of the fields, the visitor's
address and the form's own name. A form called "HIV clinic intake" says as much
in a subject line as an answer does. The mail does name your site, and the
link holds the form's id.

### Who can open the link

Only an administrator of the site can open a form's entries. An editor can't,
and neither can someone without an account. If **Notify email** is a shared
inbox, such as a front desk's, the people reading it learn that something
arrived, but the link doesn't open for them unless they are administrators.
Before you choose the link, change the address to an administrator's, or
decide who will check the **Entries** tab.

### Where answers are still sent

This setting changes the notification only. Answers can still leave Kiln in:

- **The visitor's confirmation email**, when its subject or text uses
  `[field:…]` tokens. It never repeats text a visitor typed, only choices,
  numbers, dates and the visitor's own address
  ([Answers the autoresponder may repeat](#answers-the-autoresponder-may-repeat)).
  When you choose the link on such a form, the
  **Notifications** tab says so: *This form's confirmation email still sends
  the visitor the answers its text names with [field:…]. Change that on the
  Confirmations tab.* See [Autoresponder](#autoresponder-468).
- **The `form.submitted` webhook**, which carries every answer to each
  endpoint subscribed to it.

Mail that was already sent can't be called back.

### Before you upgrade or roll back notification contents

- **Upgrading with `KILN_CRYPTO_PROFILE=pq_required`:** every existing form is
  on the installation's default, so its mail stops holding answers. Check who
  receives each form's mail first. To go on mailing the answers of one form,
  choose **The submitted answers** on it after the upgrade.
- **During a rolling deploy,** a server on the previous release ignores the
  setting and mails the answers. Don't rely on the link until every server
  runs the new release.
- **After a rollback,** the older release mails the answers for every form. See
  [Rolling back past form mail without the answers](releasing.md#rolling-back-past-form-mail-without-the-answers).

## Send visitors to another page after they submit

After a successful submission, a form can send the visitor to a page on your
site or on another site your admins allow, such as a booking page (#2264).
Without a redirect, visitors see the success message. The reasons for this
design are in
[ADR 0100](decisions/0100-a-form-leaves-its-site-through-a-200-page-with-refresh-and-only-for-exact-origins-its-admins-list.md).

You need the **admin** role on the site. Before you set the first redirect,
read [Before you upgrade or roll back form redirects](#before-you-upgrade-or-roll-back-form-redirects).

1. **Choose the final address.** For a page on your site, use a path such as
   `/thanks`. Open the page first and check that it doesn't
   [redirect to another host or port](#avoid-addresses-that-redirect-elsewhere).
   If it does, use the final address in full, such as
   `https://booking.example/thanks`.
2. **If it's a full address, allow its site.** Skip this step for a path, or
   for an address on this site's main address. Otherwise, open **Forms**
   (`/editor/forms`) and click **Form settings**. Under **Where forms may
   redirect**, add its site to **Other sites forms may redirect to**, one site
   per line. For the address above, that's `https://booking.example`. Click
   **Save**. You should see **Redirect sites saved.**
3. Go back to **Forms**, click the form's name, and open its
   **Confirmations** tab.
4. Enter the path or full address in **Redirect after submission
   (optional)**. Keep a **Success message** too, because embeds and forms
   whose redirect can't be used show it. Click **Save**. You should see
   **Saved.** If the redirect leaves this site, a note under the field says
   *This redirect leaves this site. The other site decides what visitors see
   there, and can send them somewhere else.*
5. **Test it.** Click **Preview** and submit a test entry. Check that you
   reach the right page, then find the entry in the form's **Entries** tab.
   If visitors use several addresses or languages, or an embedded form, test
   those too.

To stop redirecting, clear the field and click **Save**.

### Paths and full addresses

| You enter | Where the visitor goes | Needs listing? |
| --- | --- | --- |
| A path, such as `/thanks?from=form#next` | That path on the host the visitor is using. In an embed, the **Continue** link uses this site's main address instead. | No |
| A full address on this site's main address | That exact host and port, even if the visitor is using another of this site's addresses. | No |
| A full address anywhere else, including this site's other addresses | That exact host and port. | Yes |

The help under the field shows the site's **main address**: its custom
domain if it has one. Otherwise, the default site uses `PUBLIC_BASE_URL`, and
any other site uses its slug under the base host. A custom domain or slug
address has the same scheme and port as `PUBLIC_BASE_URL`.

- **Paths are kept as you type them**, apart from spaces around them. Kiln
  adds no language, answers or anything else. Without a language prefix,
  published pages open in the site's default language, not the visitor's
  saved one. A path can use the saved language if its page does, such as
  `/membership`. For a particular language, include its prefix, such as
  `/fr/merci`.
- **Full addresses stay full addresses.** Kiln makes the scheme and host
  lowercase and leaves out the scheme's usual port (443 for HTTPS). The rest
  stays the same. On Kiln's own page, an address on the site's main address
  becomes a redirect to its path if it has the host and port the visitor is
  using. Otherwise the visitor gets the **Continue** page described below.
- **If the site's main address changes**, including its scheme or port, full
  redirects to the old one stop being used unless you list it.
- **A form can't redirect to its own submission address**: `/forms/<slug>`
  or `/api/forms/<slug>`, with or without a language prefix. Kiln checks
  paths and full addresses on the site's main address. It treats an address
  on a listed host as another site, even if that host is also yours, so
  don't enter the form's own address there either.

### What a redirect can contain

Kiln refuses anything it can't read in one clear way:

- **Start:** a path starts with one `/`. A full address starts with
  `https://`. `thanks`, `//example.com`, `#thanks`, `mailto:` and other
  schemes are refused.
- **Length:** up to 2,048 bytes.
- **Characters:** letters, digits and common URL symbols, all ASCII. No
  spaces, control characters, quotes, backslashes or angle brackets. Encode
  spaces and accented letters, for example `/Thank%20you`.
- **Percent encoding:** every `%` must start a complete code, and the decoded
  text must be valid UTF-8. An encoded slash (`%2F`), backslash (`%5C`) or
  control character is refused everywhere, including queries and fragments.
  **`?next=/page` works, but `?next=%2Fpage` doesn't.** Kiln decodes only
  once, so `%252F` is allowed.
- **Path:** no `.` or `..` segments, plain or encoded. A path on this site,
  including one in a full address on its main address, can't contain `//`
  either. Plain slashes are fine in a query or fragment.
- **Host:** no username, password or `@`, no dot at the end, and no empty
  labels or underscores. Write an international name in ASCII (Punycode),
  such as `xn--exmple-cua.com`. Write an IPv4 address the usual way, such as
  `192.0.2.10`. Other spellings, such as `127.1`, are refused. Kiln's
  handling of international names hasn't been compared with real browsers.
- **Port:** leave it out for the usual port, or use 1 to 65535 with no zeros
  at the start. An empty port (`https://example.com:/`) is refused. Any port
  other than the scheme's usual one makes a different site.

Plain HTTP works only in development, test and e2e builds, and only for
hosts on the same machine: `localhost`, `127.0.0.1` and `[::1]`. Of these, only
`localhost` and `127.0.0.1` can be listed. Production builds never allow it,
and no environment variable changes that. A production site whose main
address uses plain HTTP can still redirect to paths.

### Choose which other sites are allowed

**Other sites forms may redirect to** holds up to 16 **exact origins**, each
up to 253 characters: the scheme, host and, if it isn't the usual one, port.
Don't add anything after that, not even a `/`.

| Entry | Allows |
| --- | --- |
| `https://example.com` | `https://example.com` and any page there, but not `https://www.example.com` or port 8443 |
| `https://www.example.com` | `https://www.example.com` only |
| `https://example.com:8443` | `https://example.com` on port 8443 only |
| `https://example.com:443` | The same as `https://example.com`, which is how Kiln saves it |
| `https://*.example.com`, `https://example.com/thanks`, `http://example.com` | Nothing. Kiln refuses the list. |

IPv6 addresses can't be listed, and neither can the same origin twice, even
in two spellings. An empty list means **this site only**. Each site has its
own list, which its admins manage. No environment variable or operator
setting adds to it, replaces it or limits it.

List only sites you trust. **Kiln can't control what a listed site does**,
including its own redirects.

When you remove a site, its redirects stop from Kiln's next check. Kiln can't
change a page a visitor already has, including its **Continue** link or its
automatic move. You can still change a form's other settings without changing
its redirect. Kiln uses the redirect again if you list its site again.

### What visitors see

Kiln saves the entry first, then reads the form's redirect again and checks
it. A full address anywhere but the site's main address also means reading
the list again. Nothing the visitor enters can choose or change the redirect.
Spam and held entries get the same kind of response, and so does a submission
caught by the honeypot, although Kiln doesn't save that one.

| Form | After a successful submission |
| --- | --- |
| **Kiln's own page, going to a path** (or a full address on the main address, if its host and port are where the visitor sent the form) | A `303` to the path, with `Cache-Control: no-store`. |
| **Kiln's own page, going to any other allowed address** | A page with the success message, a **Continue** link and the exact address. It moves on by itself with `Refresh: 0; url=…`, without JavaScript. It says *another site*, or *another page* for a full address on this site's main address. A screen reader may not have time to read it. |
| **Embed** | The success message, a **Continue** link that opens in the top window, and the address as text. **Embeds never move by themselves.** A sandboxed frame can block the link, so visitors can copy the address instead. |
| **JSON** | `redirect_url`, only if the check passes. See [Where to send the visitor next](api.md#where-to-send-the-visitor-next). |

Kiln uses the same **Continue** page in every browser. It doesn't change
`form-action 'self'` in the pages' security policy. An embed leaves out a
path's link and address if Kiln can't work out this site's address.

Kiln adds no answers or entry ID to the address, and sends no referrer for
the `303`, the automatic move or **Continue**. The other site can still see
what a site normally sees on a visit, such as the visitor's IP address, and
the whole address you entered except its `#` part. A script there can read
the `#` part too. Don't put anything private in the address.

**If a redirect check fails after the entry is saved, the entry stays
saved.** The visitor sees the normal success message, and Kiln logs a
warning. The warning has the form ID and a reason, but no answers or URL:

```text
form 5f0e2a7c-3b1d-4c8e-9a61-2d7b8e4f1c90: its redirect was not used after a submission (:origin_not_allowed); the success message was shown instead
```

| Reason in the log | Meaning |
| --- | --- |
| `:origin_not_allowed` | The address isn't on this site's main address, and its site isn't listed. |
| `:origins_unavailable` | The list couldn't be read. |
| `:form_unavailable` | The form couldn't be read again, perhaps because it was deleted. |
| `:own_form` | It's now the form's own submission address, perhaps because the form's slug changed. |
| `:invalid`, `:https_required`, `:not_normalized` | The saved value isn't safe, isn't HTTPS, or isn't in the form Kiln saves. |
| An error's name, `:exit` or `:throw` | Something else failed during the check. |

This covers only the redirect check. An error elsewhere in the request can
still give the visitor an error page.

### Avoid addresses that redirect elsewhere

Don't use a path, or a full address on this site, that then redirects to a
different host or port. That includes going from `example.com` to
`www.example.com`. **Enter the final address in full instead**, and list its
site unless it's this site's main address.

We tested this with a small copy of Kiln's form setup, not Kiln's real pages.
**Chromium 149** blocked the last step because of `form-action 'self'`. The
entry was saved, but the visitor stayed on the form and might send it again.
**WebKit 26.5** followed the redirect. **Firefox wasn't tested.**

### What the Back button does

We tested Kiln's real pages in headless Chromium 149.0.7827.55, WebKit 26.5
and Firefox 151 (on Linux), with JavaScript off, over local HTTP:

- **After an automatic redirect**, Back went to the form, and no second entry
  was saved.
- **If the automatic move fails and the visitor uses Continue**, the first
  Back can go to the other site once more. The second Back shows the form.
  The test made the automatic move fail by having the other site answer with
  a `204`. The success page for a form without a redirect doesn't send
  visitors away again. This one extra trip is an accepted tradeoff.
- **In WebKit, going Back after leaving the success page stored a second
  entry.** This happened after **Continue**, both on Kiln's own page and in an
  embed. It also happened on the success page of a form without a redirect.
  Playwright, the tool we used, may skip a confirmation that Safari shows, so
  Safari may behave differently.

**Don't count on a form being sent only once.** A redirect doesn't prevent
duplicate entries.

In Chromium and Firefox, Back stored no second entry in these tests. We
haven't tested real Safari, HTTPS, custom domains, a slow destination or Firefox on macOS.

### When a saved redirect isn't being used

When you open the form in the builder or save any of its settings, Kiln
checks the saved redirect. If Kiln couldn't use it, the **Confirmations** tab
says *The saved redirect isn't being used, so visitors see the success
message. Check that its site is this site's main address or is listed in Form
settings, or enter a different redirect.*

**This note can go out of date while the page stays open.** Reload the page
after changing the list or the site's address.

1. Check for an old full address or a site that was removed from the list.
   Enter the new address, or list the site again if you still trust it.
2. Check that the redirect isn't the form's own address. This can happen if
   the form's slug changes.
3. If both are fine, the list may be unreadable. Open **Form settings** to
   check. If the list couldn't be read, reload the page. If it still can't be
   read, ask your operator to check the server log.
4. Submit a test entry to check the fix.

### Redirect errors you can see

When Kiln refuses a redirect, it saves nothing on the **Confirmations** tab
and keeps what you typed. The same is true of the list in **Form settings**.

| Message | What to do |
| --- | --- |
| Enter a path on this site that starts with one / (like /thanks), or a full address that starts with https://. … | Check the redirect against [What a redirect can contain](#what-a-redirect-can-contain). Encoded slashes are a common cause. |
| A full address must start with https://. | Use the page's HTTPS address. |
| A form can't redirect to its own address. Choose another page. | Choose a page that isn't the form's submission address. |
| That address isn't on this site, and its site isn't on the list in Form settings. … | List the exact site in **Form settings**, or use a path. This site's other addresses need listing too. |
| The list of allowed redirect sites couldn't be read, so this address couldn't be checked. Nothing was saved. Try again. | Try again. Paths and addresses on this site's main address don't need the list. |
| “…” isn't an exact site address. … | In **Form settings**, remove any path, trailing `/`, query, login details or wildcard. Use HTTPS, and check the host and port. |
| “…” is on the list more than once. | Remove the duplicate. It may be spelled differently, such as with port 443. |
| This list couldn't be read, so it can't be changed right now. Reload the page to try again. Redirects to other sites are off until it can be read. | Reload **Form settings**. Kiln hides the list so that you can't replace it with an empty one by mistake. |

A list with more than 16 entries, or an entry over 253 characters, is
refused with an error showing the limit.

### Who can change redirects

Only site admins can change a form's redirect or manage their site's list.
Kiln's `:forms` system actor can read the list but not change it. The list
(`SiteFormRedirects`) isn't available through JSON:API or GraphQL.

When a person changes the list, the [security log](security-events.md)
records that the `site_form_redirects` setting changed, but **not the list
itself or its old value**. Changing a form's own `redirect_url` isn't
recorded there.

### Before you upgrade or roll back form redirects

The `add_form_redirects` migration only adds things: the nullable
`forms.redirect_url` column and the `site_form_redirects` table. Existing
forms don't change until you give them a redirect.

- **Update every node before you set a redirect.** v1.13.0 ignores redirects
  and shows the success message, so during a rolling deploy, what a visitor
  sees depends on the node that handles their submission.
- **You can roll back the app** without rolling back the migration. This
  keeps the column and the list. v1.13.0 shows success messages, so don't
  rely on visitors reaching a redirect page while it's running. After you
  upgrade again, Kiln checks the saved redirects before using them.
- **Rolling back the migration deletes every saved redirect and every site's
  list.** Its `down` drops both the column and the table.
- **Neither kind of rollback reopens an inactive form.** Redirects don't
  control whether a form accepts entries.

We didn't test the two releases running together. On a database with this
migration, v1.13.0's 530 form and org-settings tests passed.

We also haven't tested the new admin controls with a keyboard or on narrow
screens. Native speakers haven't reviewed the Spanish and French text.

## Open and close a form on a schedule

A form can take entries only between two times, such as a sign-up that opens
on Monday at 09:00 and closes on Friday at 17:00 (#2264). You need the
**admin** role.

1. Open **Forms** (`/editor/forms`), click the form's name, then click
   **General**.
2. Find **Availability**. The badge beside it says what the form does now:
   **Open now**, **Not open yet**, **Closed** or **Inactive**.
3. In **Opens**, pick the date and time the form starts taking entries. In
   **Closes**, pick when it stops. Leave either one blank for no limit on that
   side. The line under them names the zone you are typing in, for example
   *Times are in Europe/London, the form's time zone.* It is the form's
   **Time zone** on the same tab, or the deployment's default when that is
   empty. If you change **Time zone** in the same save, the times are read in
   the new zone: they keep the clock times shown, so the form opens and
   closes at a different moment. When **Time zone** holds a zone the server
   knows that differs from the saved one, and **Opens** or **Closes** has a
   value, a notice under them says so before you save, for example *When you
   save, Opens and Closes are read in America/New_York, the new time zone.*
   Clearing **Time zone** counts as a change to the deployment's default
   zone. Change the times too if the moment should stay the same.
4. Click **Save**. The message *Saved.* appears and the badge shows the new
   state.

How the schedule works:

- **The form is open from Opens and closed from Closes.** With **Closes** at
  17:00, a submission at 16:59:59 is stored and one at 17:00:00 is refused.
- **Kiln stores both times in UTC.** A time that a clock change skips is
  moved to just after the change. A time that happens twice when the clocks
  go back means the first of the two.
- **A closed form shows its message, not its fields**, on a page's form
  block, on its own page and in the embed. See
  [Say why a form is closed](#say-why-a-form-is-closed).
- **The schedule is checked first.** A submission to a closed form is
  refused before its fields are checked, and nothing is stored. A bot caught
  by the honeypot gets the same answer as a person.
- **Pages can take a few minutes to show the change. Submissions are refused
  on time.** A form's own page is sent with
  `Cache-Control: public, max-age=60, stale-while-revalidate=300`, so a
  browser or a CDN can keep showing the fields for a few minutes after the
  form closes, or the closed message after it opens. Kiln decides the state
  when it renders a page, not when it caches the page's content, and a page
  with a form block carries the state in its `ETag`. A visitor who sends the form from an
  old page gets the closed message.

What can go wrong:

- **"must be later than the opening time".** **Closes** is at or before
  **Opens**. Nothing on the tab is saved.
- **"Enter the opening time as a date and a time, like 2026-12-01 09:00."**
  (or the same for the closing time). The value isn't a date and a time.
  Nothing on the tab is saved.

## Limit how many entries a form takes

A form can stop after a number of entries, or after one address has sent it
a number of times (#2264). You need the **admin** role.

1. Open the form in the builder and click **General**.
2. Under **Availability**, fill in **Maximum entries** for the most entries
   the form takes in total, or **Maximum entries per email address** for the
   most one address may send. Leave a box empty for no limit.
3. Click **Save**.
4. Click **Entries**. With **Maximum entries** set, the tab says how many are
   stored, for example *48 of 50 entries stored.* Once the form is full it
   adds *The form is full and refuses new entries.* While a full form is
   still active, the tab also offers **Deactivate this form** (see below).

### How Maximum entries counts

- **It counts the entries stored now, spam left out.** Deleting entries makes
  room again, whether you delete them on the **Entries** tab, by
  [retention](#delete-old-entries-automatically) or by
  [erasure](#erase-entries-by-email-address). Marking an entry spam frees its
  place too, and marking a spam entry reviewed takes one.
- **A full form keeps a spam entry in spam** (#3813). Click **Mark as
  reviewed** on one while the form holds **Maximum entries**, and it stays
  in spam. The message says *This form already holds its maximum number of
  entries, so 1 entry stays in spam. Delete entries or raise Maximum entries
  to make room.* An entry that is already new or reviewed counts already,
  so marking it reviewed always works. The per-address limit never holds an
  entry in spam: it only refuses new submissions.
- **A full form refuses every submission, spam included**, so a bot learns
  nothing a person doesn't. Spam never counts toward the limit.
- **Two visitors can't take the last place.** The count is made when the
  entry is stored, and submissions to the same form wait for each other, so
  a form never stores more than its limit.
- **A full form keeps showing its fields until a submission is refused.**
  Kiln doesn't count entries to draw a page, so a visitor can fill in a full
  form and only learn it is full after sending it. They then see the closed
  message, and what they typed is not stored. To stop people filling it in,
  close the form once it is full: click **Deactivate this form** on the
  **Entries** tab (the message says *Form deactivated.*), or set **Closes**.
  Then write a closed message on the **General** tab, so the form's page
  says why instead of answering "not found". The API's `accepting` stays `true` for a full form
  for the same reason.
- **Lowering the limit below the stored count** makes the form full at once.
  No entry is deleted.
- **After a rollback, an entry can have a status only the newer release
  knows** (#3508). The **Entries** tab shows the stored status. Until a
  release that knows it runs again, the entry counts toward neither limit,
  no notification or confirmation email is sent for it, and you can't mark it
  as spam or reviewed. You can still delete it.

### How Maximum entries per email address counts

- **It counts by the first email field the visitor fills in**, in the
  form's field order. The address is compared with spaces around it removed
  and capital letters ignored, so `Ada@Example.com` and `ada@example.com`
  are one address. Only stored entries that aren't spam count, so once an
  address's entries are deleted, by hand, by
  [retention](#delete-old-entries-automatically) or by
  [erasure](#erase-entries-by-email-address), it can send the form again. It
  is not a lifetime limit.
- **A visitor over the limit gets an error on that field:** *This email
  address has already been used to send this form.* Nothing is stored.
- **It needs an email field.** On a form without one, the box's help says
  *This form has no email field, so this limit has nothing to count until you
  add one.* A visitor who leaves an optional email field empty is not
  limited.
- **A submission scored as spam is never refused by this limit.** It is
  stored as spam, and doesn't count.
- **An entry counts under the address it was sent with** (#3843). Kiln
  notes that address on every entry when it is stored, whether or not the
  form has a limit, so a limit you add later counts the entries already
  there. Changing the form's fields afterwards doesn't move an entry to
  another address: add an email field above the old one, and the old
  entries still count under the address they gave. The note isn't on the
  **Entries** tab, in the CSV export or in the API, and goes when the entry
  is deleted. Entries stored while an older Kiln was still running, during
  an upgrade or after a rollback, have no note: they are counted by the
  field the new submission is counted on, as before.
- **The count stays quick on a large form.** It reads an index of the
  form's entries by address, so a submission doesn't look through the
  form's other entries.

**The per-address limit tells people whether an address has been used.**
Anyone who types an address and sends the form learns from the error that
the address has already sent it. Kiln doesn't check that the visitor owns
the address, so anyone can use someone else's address first, and that person
is then turned away. Use it to cut down repeat sign-ups, not where being
locked out matters, such as a vote. There is no limit per visitor or per
browser: Kiln keeps no visitor state for forms.

## Say why a form is closed

A closed form can tell visitors why, in place of its fields (#2264). You need
the **admin** role.

1. Open the form in the builder and click **General**.
2. Under **Availability**, write the text in **Message while closed**, for
   example *Registration has closed. See you next year.*
3. Click **Save**.

The message is shown before the form opens, after it closes and once it is
full. **With a message, an inactive form shows it too**: its page, its form
blocks and its embed show the message, where a form with no message answers
404 or shows nothing. The message is public: anyone who opens the form's
address can read it, even while the form is inactive.

Without a message, visitors read Kiln's own text:

| The form is | Visitors read |
| --- | --- |
| not open yet | *This form isn't open yet.* |
| full | *This form has received all the entries it can take.* |
| past its closing time | *This form is no longer accepting submissions.* |
| unable to take the file it requires | *This form can't take files right now, so it is closed. Try again later.* Always this text, never your message: see [When the site cannot take files](#when-the-site-cannot-take-files) |
| inactive | nothing: the form block is left out, and its page and embed answer 404 |

Where visitors see it:

| Where | Closed by its schedule, or inactive with a message | Full |
| --- | --- | --- |
| A form block on a page | the message, in place of the fields | the fields |
| The form's own page, `/forms/<slug>` | the message | the fields |
| The embed, `/forms/<slug>/embed` | the message | the fields |
| After sending the form on the site | a page headed **This form is closed** with the message and a **Back** link (HTTP 200) | the same |
| After sending the form in an embed | the frame shows **This form is closed** and the message | the same |

The message is drawn as
`<div class="kiln-form-closed" data-kiln-form-closed="<slug>" role="status">`,
so a theme can style it.

### Closed forms over the API

`GET /api/forms/<slug>` has four more keys. Older clients ignore them.

- `accepting`: `true` while the form takes entries by its schedule and its
  **Active** flag. A full form reads `true` until a submission is refused.
  A form with a required file field reads `false` while it can't take
  files (#2263): its site can't, or the form is not held to a human check.
- `closed_message`: the text to show while `accepting` is `false` (the form's
  own, or Kiln's default), and `null` while it is `true`.
- `opens_at` and `closes_at`: ISO 8601 in UTC, such as
  `"2026-12-01T09:00:00Z"`, or `null`.

An inactive form with a closed message answers `200` with
`"accepting": false`, `"challenge": null` and `"fields": []`. Without a
message it is a 404, as before.

A submission to a closed form, `POST /api/forms/<slug>`, answers `422`:

```json
{
  "ok": false,
  "closed": true,
  "reason": "not_open_yet",
  "message": "This form isn't open yet.",
  "errors": {"form": "is no longer accepting submissions"}
}
```

`reason` is `not_open_yet`, `ended`, `full` or `inactive`. `errors.form` is
the text an inactive form was always refused with, so a client that reads
only `errors` still shows something. An address over the per-address limit
is an ordinary field error:

```json
{"ok": false, "errors": {"email": "has already been used to send this form"}}
```

See [Embeddable forms](api.md#embeddable-forms) for the rest of the API.

## Delete old entries automatically

Kiln can delete form entries a set time after they arrive, so a form doesn't
keep visitors' data forever (#2265). Each form keeps its entries for its own
setting, or else the site's default. With neither, entries are kept until you
delete them, as before. You need the **admin** role.

To set the site's default:

1. Open **Forms** (`/editor/forms`) and click **Form settings**.
2. Under **Keep form entries**, choose **Delete entries after**: **Forever**,
   **30 days**, **90 days**, **180 days**, **365 days** or **730 days**.
3. Click **Save**. The message *How long entries are kept saved.* appears.

To set one form's own:

1. Open the form in the builder and click **General**.
2. In **Keep entries**, choose **Site default**, **Keep forever** or a number
   of days. **Site default** names what the site uses now, for example
   **Site default (90 days)**. **Keep forever** keeps this form's entries
   whatever the site default says.
3. Click **Save**.
4. Click **Entries**. The tab says *Entries are deleted 90 days after they
   arrive.* (or *Entries are kept until you delete them.*), and each entry
   shows the day it will go, such as *Deleted on 2027-03-01*.

**Keep entries** on the **General** tab, **Keep form entries** and **Erase a
visitor's entries** on **Form settings**, and **Availability** each have a
**Learn more** link to this guide.

A stored number of days that isn't one of the choices is listed with them,
so the menu always shows what is stored.

How the deleting works:

- **A job runs once a day**, at 03:40 UTC by default
  (`KilnCMS.Forms.RetentionWorker`; set
  [`KILN_FORM_RETENTION_CRON`](environment-variables.md) to
  change it, or `false` to stop it). It goes through every form of every
  site, active or not, and deletes each entry that arrived that many days ago
  or earlier. An entry goes at the first run on or after its date, so up to a
  day after the date the **Entries** tab shows.
- **With the job turned off, nothing is deleted** and the console says so
  (#3813). The **Entries** tab shows no *Deleted on* dates. In their place,
  the tab, **Keep entries** and **Form settings** say *The daily job that
  deletes entries is turned off on this server, so no entries are deleted
  until it is turned back on.* The setting can still be changed. It applies
  from the first run after the job is turned back on.
- **It deletes 1,000 entries at a time** (#3813), each batch on its own. A
  large backlog that fails part-way keeps what was already deleted, and the
  next run carries on. If the security event can't be written after
  entries went, the job logs a warning with how many and is retried.
- **Every entry is deleted, whatever its status**: new, reviewed and spam.
  Spam is still also deleted after 30 days by the
  [spam prune](#spam-moderation-477), so it goes at whichever comes first.
- **The first run deletes the backlog.** Choose 90 days for a form with two
  years of entries, and the next run deletes every entry older than 90 days.
  Click **Export CSV** on the **Entries** tab first to keep a copy. Kiln
  doesn't export entries before deleting them: there is no automatic export.
  A stored export would be one more copy of visitors' data needing its own
  retention, erasure and access control; see
  [ADR 0110](decisions/0110-form-retention-is-its-own-subsystem-with-a-cutoff-free-action-and-exports-and-account-erasure-stay-out-of-it.md).
- **Deleting entries makes room** under
  [Maximum entries](#how-maximum-entries-counts).
- **Each form that lost entries is recorded** as a `form_entries_deleted`
  event in the site's security log, with how many went and which form; never
  what they held. A run records one event per form, however many batches it
  took. See [Security events](security-events.md).
- **One form that can't be pruned doesn't stop the others.** The job logs
  `form retention: form_id=… org_id=… not pruned: …`, carries on with the
  next form and site, and then fails so Oban retries it. Batches already
  deleted from that form stay deleted.
- **If the site default can't be read**, forms that use it lose nothing that
  run. The job logs a warning and is retried. **Form settings** then says
  *This setting couldn't be read, so it can't be changed right now.*

## Erase entries by email address

When someone asks you to delete their data, you can delete every entry on
the site that holds their email address (#2265). You need the **admin** role.

1. Open **Forms** (`/editor/forms`) and click **Form settings**.
2. Under **Erase a visitor's entries**, type the address in **Email
   address**.
3. Click **Delete entries**. A dialog asks *Delete every entry on this
   site that holds this address? This can't be undone.* Click **Delete entries**
   in it.
4. The message says how many went, for example *Deleted 3 entries that held
   that address.*, and the box is emptied.

What it deletes:

- **Every entry of every form on this site in which an answer is exactly
  that address.** Spaces around it and capital letters don't matter. Every
  status is deleted, spam included.
- **Not an address inside a longer answer**, such as a message that mentions
  it. Find those on the form's **Entries** tab and delete them by hand.
- **This site only.** On a deployment with several sites, erase on each site
  that has forms.

Each request is recorded as a `form_entries_deleted` event in the site's
security log, naming you and how many entries went, even when none matched.
The address is never recorded or logged.

What it does not reach:

- **An address inside an attached file.** An entry's files
  ([Take a file on a form](#take-a-file-on-a-form)) are deleted with it,
  but Kiln doesn't look inside files for the address.
- **Mail already sent.** Notification and confirmation emails already
  delivered keep their copies. One not sent yet finds no entry and sends
  nothing.
- **Webhook deliveries already made.** The receiving system keeps what it
  got, and Kiln's webhook delivery log keeps the `form.submitted` payload
  until it is pruned, after 30 days by default. See
  [Data flows](data-flows.md#what-erasure-does-not-reach).
- **Exports already downloaded**, and backups.
- **Erasing an account doesn't do this.** Form entries aren't linked to
  accounts, so erasing a user leaves them. Erase by address here as well.
  Kiln doesn't match an erased account's address to entries on its own,
  because that would delete entries other sites hold, without their admins.
  See [ADR 0110](decisions/0110-form-retention-is-its-own-subsystem-with-a-cutoff-free-action-and-exports-and-account-erasure-stay-out-of-it.md).

What can go wrong:

- **"Enter an email address, like name@example.com."** The box doesn't hold
  an address. Nothing was deleted, and the box keeps what you typed.
- **"You don't have permission to delete this site's form entries."** You
  aren't an admin of this site.
- **"The entries could not be deleted. Nothing was deleted."** Something else
  failed, such as writing the security event. The whole request was rolled
  back.

## Duplicate a form

A duplicate copies a form's settings and fields into a new, inactive form, so
you can start a similar form without building it again. Its entries are not
copied. You need the **admin** role.

1. Open **Forms** (`/editor/forms`). Under *Your forms*, find the form and
   click the copy icon on its row. Its tooltip reads *Duplicate* and the
   form's name, then *copies its settings and fields; its entries stay with
   the original.*
2. A message says *Form duplicated (inactive until you activate it).*, and a
   new row appears: the name with ` (copy)` after it, marked **Inactive**,
   with the slug `<slug>-copy` (`<slug>-copy-2` and so on when that is
   taken).
3. Click the copy's name to open it in the builder, change what differs, and
   tick **Active (accepting submissions)** on its **General** tab when it is
   ready.

The copy's **Confirmations** template, and whether it is switched on, follow
the original's. Each field's condition is copied too, naming the copy's
fields
([Rename, reorder or delete a field a condition uses](#rename-reorder-or-delete-a-field-a-condition-uses)).

A duplicate is made whole or not at all: the copy, every one of its fields
and its autoresponder are saved together, so a duplicate that fails leaves
no partial copy behind.

What the message can say besides:

- *… The field “website” was renamed “website_2” in the copy: that name is
  reserved for spam protection.* The original has a field named `website`
  ([Fix a field named website](#fix-a-field-named-website)). The copy's field
  is `website_2` (or the next free name), and its `[field:website]` tokens
  read `[field:website_2]`. The original is not changed.
- *… The field “locale” was renamed “locale_2” in the copy: that name is
  reserved for the submission's language.* The same for a field named
  `locale` ([Fix a field named locale](#fix-a-field-named-locale)): the
  copy's field is `locale_2`, and its `[field:locale]` tokens read
  `[field:locale_2]`.
- *Couldn't duplicate “Contact”, so nothing was created. Fix the field
  “topic” in this form and try again: Options: a select field must list at
  least one option.* (with the form's and the
  field's names, and the field's error). A field of the original was saved by
  an older release with a setting Kiln now refuses, here a dropdown with no
  options. No copy exists. Open the original in the builder, click the named
  field, fix the setting its error names, and duplicate again. The same
  field also stops the original's fields being reordered
  ([Reorder fields and copy a field](#reorder-fields-and-copy-a-field)).
- A message with no field name, such as *"http://insecure.test" is not an
  allowed CSP source. …*, is about one of the original's settings, here an
  embedding origin on its **Embed** tab. No copy exists either: fix the
  setting in the original and duplicate again.
- *Couldn't duplicate “Contact”, so nothing was created. Its redirect can't
  be copied: …* (with the form's name and the reason). Kiln checks the
  redirect again for the copy. Its site may have been removed from the list,
  the list may be unreadable, or it may be the copy's own address. Fix the
  original's redirect or the list, or try again if the list couldn't be read
  ([Redirect errors you can see](#redirect-errors-you-can-see)).
- *The copy's autoresponder stays off: its template names a field the copy
  doesn't have ([field:gone]).* (with the unknown tokens). The original's
  autoresponder is on, but its **Confirmations** subject or body names a
  field it no longer has. The copy is made, with its autoresponder off; a
  renamed `website` or `locale` token is still rewritten. Fix the template in
  the copy's **Confirmations** tab and switch it on there.
- *The copy's autoresponder stays off: its template uses [field:message], and
  this email never repeats text a visitor typed. …* The original's template
  was saved by an older release that still accepted the token. The copy is
  made, with its autoresponder off. Remove the token in the copy's
  **Confirmations** tab and switch the autoresponder on there; do the same in
  the original, whose confirmations leave that token empty
  ([Answers the autoresponder may repeat](#answers-the-autoresponder-may-repeat)).
- *The copy's autoresponder stays off: its subject or body is blank. Fill
  both in the copy's settings to turn it on.* The original's autoresponder is
  on with an empty subject or body. The copy is made, with its autoresponder
  off; fill both in its **Confirmations** tab and switch it on there.

## Share a form at its own address

Every active form has a page of its own at `/forms/<slug>` on the site's
host, so you can link to it from an email, a social post or a QR code without
first making a content page to hold a form block. The page shows the form's
name as its heading, then its description and fields, inside the site's
header and footer, and posts to the same `POST /forms/<slug>` as a form block.

You need the **admin** role: the Forms pages are admin-only.

1. Open **Forms** in the console (`/editor/forms`). Under *Your forms*, each
   active form's row lists a **Hosted form** address, which is the form's page
   (for example `https://www.example.com/forms/contact`), beside its **JSON
   API** address and its embed code. An inactive form's row says it is not
   public yet instead.
2. Click the form's name to open the builder (`/editor/forms/<id>`). Under the
   form's name in the header you see the same address as a link.
3. If the header says **Not public while inactive.**, open the **General**
   tab, tick **Active (accepting submissions)** and click **Save**. The header
   now shows the address. A new form is active from the start. An inactive
   form with a [closed message](#say-why-a-form-is-closed) shows its address
   too, with *Inactive: its page shows your message while closed.*: its page
   answers with the message.
4. Click the address, or **Preview** beside it. The page opens in a new tab,
   the way a visitor sees it.
5. Copy the address and share it. A visitor who submits the form sees a
   thank-you page inside the site's header and footer: the heading **Thank
   you**, the form's success message (or *Thanks — we got your message.*
   when it has none) and a **Back** link to the page they came from. If the
   form has a redirect Kiln can use, they go there instead
   ([Send visitors to another page after they submit](#send-visitors-to-another-page-after-they-submit)).
   A submission with mistakes comes back to the form page with each error
   shown against its field.

The address follows the form's **Slug** (General tab). Change the slug and
the old address stops answering, so shared links break; Kiln does not add a
redirect for it. The same goes for the embed code (`/forms/<slug>/embed`)
and the JSON API address (`/api/forms/<slug>`), which use the slug too.

The builder warns you on both sides of the change:

- Under **Slug**, the hint says *Changing the slug changes the form's public
  address, its embed code and its API path. Links and embeds that use the old
  slug stop working: Kiln does not redirect them.*
- When you save a new slug on a form whose address answers, the message names
  both addresses, for example *Saved. The form's address is now
  /forms/contact-us. Links and embed code that use /forms/contact no longer
  work: Kiln does not redirect them.* An address answers when the form is
  active, or inactive with a [closed message](#say-why-a-form-is-closed). If
  the new address doesn't answer after the same save, for example because it
  also turns off a form with no closed message, it names only the old address.
  An inactive form with no closed message had no public address, so its save
  just says *Saved.*

Before changing the slug of a form you have shared, update the links, QR
codes and embed snippets that use it, or plan to: the old address answers 404
from the moment you save. The misses show on the **404s** tab of
`/editor/redirects`, but a redirect added there cannot point at a form, only
at content.

On a multilingual site the page answers under each language prefix too:
`/fr/forms/contact` renders the form in French and posts back to
`/fr/forms/contact`, so the thank-you page and any error messages stay in
French. The page's language comes from its address alone: the prefix, or the
site's default language when there is none, never the visitor's session.
The default language's prefix is kept on the way back, so `/forms/contact`
and `/en/forms/contact` both post to `/en/forms/contact` (with English as
the default): an unprefixed post takes its language from the visitor's
session and could answer an English page in French. The embed works alike:
`/fr/forms/contact/embed` posts to `/fr/forms/contact`, `/forms/contact/embed`
posts to `/en/forms/contact`, and a refused submission re-renders inside the
frame in the language it was posted under. A single-language site keeps the
bare `/forms/contact`.

What the page sends with it:

| Header | Value | Why |
| --- | --- | --- |
| `Cache-Control` | `public, max-age=60, stale-while-revalidate=300` | The page changes only when an admin edits the form, or when its schedule opens or closes it. A form deactivated or closed within that minute refuses the submission anyway. |
| `Vary` | `Accept-Language` | Kept as published HTML sends it. The text Kiln adds around your form (the default **Submit** label, the site's chrome) follows the address's language prefix, which is already part of the cache key. |
| `X-Robots-Tag` | `noindex` | A form is somewhere a link sends people, not content to find by search. The embed document carries `noindex` for the same reason, and forms are not listed in `sitemap.xml`. |

The page is not a route of its own. It is the last thing Kiln tries for a
`/forms/<slug>` address before answering 404, so anything else at that
address wins: a content type of your own whose path segment is `forms` keeps
its entries, and a path alias, a redirect, a locked page or a members-only
teaser at the address is served instead of the form. The form shows only
when none of those answer. Why it is not a route: [ADR 0059](decisions/0059-a-generated-page-is-served-only-as-the-last-fallback-of-the-404-funnel-not-as-a-route-or-a-reserved-segment.md).

What can go wrong:

- **404 at `/forms/<slug>`.** The form is inactive and has no
  [closed message](#say-why-a-form-is-closed), the slug is wrong (slugs
  are exact, so check the General tab), or the form belongs to another site:
  each site serves only its own forms, on its own host. The miss is recorded
  like any other 404, so it shows on the **404s** tab of
  `/editor/redirects`.
- **A different page at the address.** Something else answers at
  `/forms/<slug>` first (above). Give the form another slug, or remove the
  alias or redirect.
- **"Form not found" after sending.** The form was deactivated, deleted or
  given a new slug between the visitor opening the page and sending it. The
  answer is a 404 inside the site's header and footer, headed **Form not
  found**, saying *This form doesn't exist or no longer takes submissions.*
  Nothing is stored. A form deactivated with a closed message, or one that
  closed on its schedule or filled up, answers a page headed **This form is
  closed** with its message instead.
- **No Back link on the thank-you page.** The link goes back to the page the
  visitor sent the form from, taken from the browser's `Referer`. It is left
  out when the browser sent none, when it names another host, or when its
  path starts with `//` or `/\`, which a browser would read as another host.

## Embedding on another site

The builder's **Embed** tab hands out a one-line snippet
(`<script src=".../embed.js" data-kiln-form="<slug>">`) that drops a
self-sizing iframe of `GET /forms/<slug>/embed` onto a third-party page.
While the form is inactive, the tab says what visitors get instead: “Form not
found”, or your [message while closed](#say-why-a-form-is-closed) if you saved
one.

**Choosing the form's language.** Without anything else the embedded form is
in the site's default language. On a multilingual site, add
`data-kiln-locale` to the snippet to pick another:

```html
<script src="https://cms.example.com/embed.js" data-kiln-form="contact" data-kiln-locale="fr"></script>
```

The frame then loads `/forms/contact/embed?locale=fr`: the labels Kiln adds
(the default **Submit**, the error messages) are in French, and the form
posts back to `/fr/forms/contact`, so a refused submission and the thank-you
message stay in French. The value is checked against the languages the site
serves. One it doesn't serve, or a typo, gets the default language rather
than an empty frame. A snippet without the attribute works as before. A
language prefix on the address itself (`/fr/forms/contact/embed`) still wins
over `?locale=`.

That route serves its own CSP, because the site-wide `frame-ancestors 'self'`
would block the iframe. Which parents may frame it is set **on the form**, in
the Embed tab's *Who may embed this form* control, falling back through this
org's own default (`SiteEmbedSettings`, #1131) and then the deployment-wide
`EMBED_ORIGINS` for forms that leave it alone (see
[`KilnCMSWeb.Embed`](../lib/kiln_cms_web/embed.ex) and
[`KilnCMS.Forms.EmbedPolicy`](../lib/kiln_cms/forms/embed_policy.ex)):

| Embed tab | `frame-ancestors` | Effect |
| --- | --- | --- |
| **Use this site's default** (unset — the default) | this org's `SiteEmbedSettings`, or `EMBED_ORIGINS` if this org has set none | The multi-org setup: one setting per org, every form in it. |
| **This site only** | `'self'` | Cross-site embedding off for this form, whatever the org or the deployment allows. |
| **Only these sites** | `'self' https://acme.com https://blog.acme.com` | This form's own allowlist, **instead of** the org's or the deployment's. `'self'` is always kept, so allowlisting a partner never removes same-origin framing. |

An org's own default (`SiteEmbedSettings`, admin-only) works the same way one
rung up: unset inherits `EMBED_ORIGINS`, `[]` closes every form in the org
that has none of its own, and a list replaces the deployment's for the org.

And the deployment default itself, for an org that has set no default of its
own:

| `EMBED_ORIGINS` | `frame-ancestors` | Effect |
| --- | --- | --- |
| unset or blank (**default**) | `'self'` | Cross-site embedding off. The snippet still works on pages served from the form's *own* origin. |
| `https://acme.com,https://blog.acme.com` | `'self' https://acme.com https://blog.acme.com` | The intended production setting for a single-org deployment. |
| `*` | `*` | Any site may frame the form. |

**The operator's list is a ceiling on a multi-org deployment** (#1133, #1618).
While `EMBED_ORIGINS_LOCKED` is on, `EMBED_ORIGINS` is the *most* any form or
org in the deployment may open as well as the default: a form's or org's own
list may narrow it (a subset, or "This site only") but every entry must be
covered by it — same scheme, same port, the same host or a subdomain of a
`*.`-wildcarded one. An admin who saves an entry outside it is refused, with
the message naming the refused entry and *not* the ceiling (which on a shared
deployment would list every other org's partners), and told to ask the
operator. The Embed tab and the site-wide embed settings say a cap exists when
one does. With the cap off nothing above changes; `EMBED_ORIGINS=*` under the
cap is a ceiling of everything, and an unset `EMBED_ORIGINS` under the cap
closes framing deployment-wide whatever a tenant writes.

**Unset, `EMBED_ORIGINS_LOCKED` turns itself on once a second organization
exists** (#1618). With one organization the operator and the org admin are the
same party, so the org's own lists stand; the create that makes the deployment
multi-org turns the cap on immediately, with no restart. `EMBED_ORIGINS_LOCKED=true`
caps a single-org install too, and `EMBED_ORIGINS_LOCKED=false` keeps every
org's list uncapped however many there are — the behaviour of every release
before 0.11.

**What that does to lists already saved.** Nothing is rewritten. A form's or
org's list that names a site outside `EMBED_ORIGINS` is clamped when the embed
page is served: the uncovered entries are dropped from `frame-ancestors`
(within a minute, the embed page's cache window), so those sites get a blank
iframe, and saving that list again — or any list naming them — is refused.
Other edits to the form still save. **If `EMBED_ORIGINS` is unset, the ceiling
is same-origin only, so every cross-site embed on the deployment stops** until
the operator lists the sites in `EMBED_ORIGINS` or sets
`EMBED_ORIGINS_LOCKED=false`. Kiln warns about clamped lists — by count, never
by origin or org — at boot, when the second organization is created, and on
`/editor/system`. Turning the cap off again restores the saved lists as they
were.

**The default is closed** (#562). Copying the snippet onto an external site
before allowing that site renders a blank iframe and a CSP violation in that
site's console — the builder's Embed tab says so, and also shows the origins
that will actually be served for *that* form, so you can check a host before
pasting the snippet there.

**Your own logs will tell you too** (#650). A browser framing the embed page
sends Fetch Metadata (`Sec-Fetch-Dest: iframe` with a `Sec-Fetch-Site` that is
not `same-origin`), so when that arrives and the form's policy is closed the CMS
logs a warning naming the parent origin — and naming *which* of the settings
closed it, so you edit the one actually in force rather than the one you happen
to know about. At most once an hour per node, so a busy embed route cannot flood
the log. Note a sibling subdomain counts as blocked: `frame-ancestors 'self'`
matches the *origin*, so `https://blog.acme.com` framing `https://acme.com`'s
CMS needs an allowlist entry like any unrelated host.

(The warning still only ever names "this form's own" or `EMBED_ORIGINS` — an
org default of `[]` that closed the form reads as "this form's own" in the
message, a known imprecision documented on `KilnCMS.Forms.EmbedPolicy`. The
*policy* served is always correct; only this log line's wording can point at
the wrong one of the two commoner settings.)

The warning fires only while the policy allows **nobody**. A *partial* list —
one parent allowed, another forgotten — leaves the forgotten parent just as
blocked, and silent: the CMS cannot tell an omission from a deliberate refusal.
Check the list the form's Embed tab shows you.

Why not leave it open? The embed page carries no ambient credentials — it is an
anonymous public form, and a cross-site iframe never receives the `SameSite=Lax`
session cookie — so there is no session to steal. But framing is itself the
attack: any site could overlay the form invisibly and harvest into *your*
submissions table under *your* org's branding, and submission is deliberately
CSRF-free (see below), so nothing else stands behind it.

A malformed `EMBED_ORIGINS` **closes** the policy rather than widening it: every
entry must look like a CSP host source, and one bad entry discards the whole
list for `'self'` (with a warning on stderr) instead of applying the rest. Two
shapes this catches — a `*` mixed into a list, which would otherwise render
`frame-ancestors * https://acme.com` and grant every site while looking like an
allowlist; and an entry containing `;`, which would append further directives to
the header, since `frame-ancestors` is the last one emitted. Write
`EMBED_ORIGINS=*` on its own if you mean "any site".

A form's own list is stricter still, because it comes from a settings form
rather than from the operator's shell: each entry must be a **full origin**
(`https://acme.com`, optionally `*.`-prefixed on the leftmost label, optionally
with a port — `http://` only for `localhost`), and a bad entry is **refused at
save**, naming itself, rather than silently dropped. Same predicate as the
per-site CSP additions in Code Injection
(`KilnCMS.CMS.Validations.CspOrigins`).

**Per form, because forms are org-scoped** (#648). `'self'` is the *form's*
origin — on a multi-org instance each org resolves to its own `custom_domain` or
`<slug>.<base_host>` (see `KilnCMSWeb.Tenant`), so one org's page framing
another org's form is cross-site and needs an allowlist entry. `EMBED_ORIGINS`
has no tenant dimension, so as a deployment-wide allowlist it has to be the
*union* of every org's embedders — and that union is what every org's forms
would become framable by, which is the overlay-and-harvest attack above one
tenant boundary over. Set the allowlist on the form (or, for a whole org at
once, on `SiteEmbedSettings`) instead and each org authorises only its own
embedders; a form's list replaces the org's and the deployment's rather than
extending them, so a form — or an org — can narrow below what someone else
needed added globally.

Who owns the setting follows the risk: `frame-ancestors` on this page governs
who may overlay *this org's* form and harvest into *this org's* submissions, so
an org admin sets it, at either grain. It grants nothing across the tenant
boundary — framing org B's embed page conveys no access to org A. There is no
operator ceiling over it for the same reason: an org admin may open framing on
their own forms, or their own org's default, that `EMBED_ORIGINS` leaves
closed (see #1133 for the residual this leaves for a hosted deployment).

**On a multi-org deployment, set an org default (`SiteEmbedSettings`) rather
than `EMBED_ORIGINS`.** One setting per org reaches every form in it that
hasn't been given its own list, without touching another org's; leave
`EMBED_ORIGINS` unset the way #648 already recommended. A form (or an org)
that has been given no default of its own still inherits the next rung
up — for an org with no default configured, that is still the deployment's
shared union exactly as before #1131, so an org that wants isolation has to
actually set its own default, not merely rely on nobody else changing
`EMBED_ORIGINS`.

**Revoking an origin takes up to a minute to reach everyone.** The embed page is
served `Cache-Control: public, max-age=60`, so a shared cache or a browser that
fetched it in the preceding minute can keep replaying the older, more permissive
policy after you narrow the list. There is no purge to issue; wait a minute
before treating a revocation as in force.

**An embedded form that asks for a human-verification check** (#2249) draws
the widget inside the iframe and loads one small script of its own,
`/assets/js/challenge_static.js` (the embed never loads `app.js`). Its
policy then gains the provider's sources in `script-src` and an explicit
`frame-src 'self' <provider sources>`, on the form, its thank-you page and a
refused re-render: `https://challenges.cloudflare.com` for Turnstile;
`https://www.recaptcha.net/recaptcha/` and `https://www.gstatic.com/recaptcha/`
in `script-src` and `https://www.recaptcha.net/recaptcha/` in `frame-src` for
reCAPTCHA; a plugin provider's own declared sources. Every other form's
embed policy is unchanged. The iframe is served from the site's own host, so the token is
solved there and the parent page's host needs no configuration.

## Abuse protection

No CSRF on the submission endpoints (they're anonymous, and fired artifacts
couldn't carry a token). Instead:

- **honeypot** — a hidden `website` input; a filled honeypot gets a *fake
  success* and stores nothing;
- **rate limit** — the tight per-IP `form` bucket (20/min);
- **byte budgets for files** (#2263) — 40 MB a minute per address and 2 GB
  in ten minutes per form, and a file is read only after every other check
  ([File limits](#file-limits));
- server-side validation of every declared field (unknown keys dropped);
- **human verification** (#2249), per form and off by default: with the
  form's **General** tab's "Ask visitors to complete a human-verification
  check" ticked, the form draws the widget of the operator's provider, or of
  the site's own when a site admin has set
  [the site's own keys](human-verification.md#a-sites-own-keys)
  (Cloudflare Turnstile, Google reCAPTCHA v2 or a plugin's), and every
  submission must carry its token. Only after the fields validate and the
  honeypot is empty is the token checked. A refused token gets the form back
  (`422`); a submission with no token, one solved on a host the form doesn't
  accept, or one that could not be checked (the provider could not be asked,
  the server could not run the check, or the site's own settings can't be
  used) is **held**: stored as
  `:spam` and never acted on. With a widget the visitor has to click
  (reCAPTCHA's checkbox), the first click on submit without a token asks
  them to complete it ("Complete the check above, then send again.") and the
  second sends. With such a provider the **General** tab says so under the
  box: "Visitors will tick a checkbox before sending. Without it,
  submissions are held in Spam for review." Needs a provider, the operator's
  or the site's; the box's **Learn more** link opens
  [Public forms](human-verification.md#public-forms). When Spam holds
  entries solved on a host the form doesn't accept, the **Entries** tab
  says how many and names `CHALLENGE_HOSTNAMES`; see
  [Review held submissions](human-verification.md#review-held-submissions).
  The first such entry on a form also raises the site's
  `form_held_wrong_host` [security alert](security-alerts.md#what-raises-an-alert)
  (on by default; **Form entries held for another host** on
  `/editor/security-alerts`) and records *Form entry held: verified on
  another host* in the security log, once per form rather than per entry,
  so the site's admins hear of it before Spam retention deletes the
  entries. When the site's own settings can't be used, the site's admins get
  the `form_check_unusable` alert (on by default; **Human verification can't
  be used**) and the security log records *Human-verification settings can't
  be used*, once for the site rather than per form; see
  [Get your forms working again after the alert](human-verification.md#get-your-forms-working-again-after-the-alert).

A browser submission that fails validation gets a `422` carrying the same form
again (#1683), on-site inside the public layout and embedded inside the iframe
document: the visitor's values for the form's own fields filled back in, each
error shown against its field (`aria-invalid`, `aria-describedby`), and a
focused summary on top that links to each field by its label. The honeypot is
always rendered empty. The JSON endpoint still answers `{ok: false, errors}`.

Following a summary link moves focus to the field, so the visitor can type or
choose straight away. For radio buttons, a checkbox group or a rating, the
link goes to the group's first option, and the page keeps the group's
question in view above it. A hidden field's error ("This value is too long.")
is listed without a link, because a hidden input cannot take focus.

The messages in the HTML form are Kiln's own sentences, in the form's
language. The JSON endpoint keeps returning the short English fragments as its
`errors` values, because clients match on them:

| HTML form says | `POST /api/forms/<slug>` returns |
| --- | --- |
| Enter a number of at least 0.5. | `must be at least 0.5` |
| Enter a number of at most 10. | `must be at most 10` |
| Enter a number in steps of 0.25. | `must be a multiple of 0.25` |
| Choose a rating from 1 to 5. | `must be a rating from 1 to 5` |
| This value is too long. | `is too long` |
| Enter a time in 24-hour format, like 14:30. | `must be a time (HH:MM)` |
| Enter a date and a 24-hour time, like 2026-12-01 14:30. | `must be a date and time (YYYY-MM-DDTHH:MM)` |
| Choose a date or time that hasn't passed. | `must not be in the past` |
| Choose a date on or after 2026-12-10. | `must be on or after 2026-12-10` |
| Choose a date on or before 2026-12-20. | `must be on or before 2026-12-20` |
| Choose a time no earlier than 09:00. | `must be no earlier than 09:00` |
| Choose a time no later than 17:00. | `must be no later than 17:00` |
| Choose a time in steps of 30 min, counting from 09:00. | `must be a time every 30 minutes from 09:00` |

A file field's messages are under
[What visitors see on a form with a file field](#what-visitors-see-on-a-form-with-a-file-field). The JSON endpoint takes no file,
so of those it returns only `can't be sent through the API`
([File fields over the API](#file-fields-over-the-api)).

The number keeps the server's form (`0.5`, never `0,5`) in every language,
because it is the value the visitor has to type and a number input takes a
period. A step counts from the field's minimum, so the HTML says "in steps
of".

## Spam moderation (#477)

Post-storage triage on top of the pre-storage defenses above: every accepted
submission is scored by the `Kiln.Forms.SpamCheck` registry (the
`Kiln.Advisory` shape, adapted to a weighted score instead of a
severity-tiered finding — see the module docs for the plugin contract).
Shipped core checks:

| Check | Signal | Weight |
| --- | --- | --- |
| `LinkDensity` | 3+ links in the free-text fields | 40 |
| `DisallowedKeywords` | matches the org's own keyword list (`FormSpamSettings`, edited on `/editor/forms/settings`) | 50 |
| `FillTime` | submitted in under 1.5s of the form rendering (a signed, unforgeable "now" token rides in a hidden field) | 30 |
| `LocaleMismatch` | predominantly non-Latin script against a Latin-script declared locale | 35 |

Weights sum; a submission at or past `Kiln.Forms.SpamCheck.threshold/0`
(default 50) is stored `:spam` — never a hard reject, since the score can be
wrong and the row is still worth an admin's eyes. A `:spam` submission never
reaches the autoresponder or the `form.submitted` webhook (see Side effects
below); everything else about it, such as CSV export inclusion, is an admin
decision, not automatic.

A submission **held** by human verification (#2249) has the threshold added
to its score, so it is always `:spam`. That is done by the scorer itself,
not by a registry check, so a plugin cannot unregister or reweigh it; checks
do see the outcome as the `:challenge` fact
(`Kiln.Forms.SpamCheck.Context.fact/3`: `:passed`, `:missing`,
`:wrong_host`, `:unavailable`, or `nil` when the form asked for none). The
Entries tab marks each entry of a form that asks with a **Verified** or
**Held** badge; the CSV export carries the outcome in its last column,
`challenge` (see [Read entries after a rename](#read-entries-after-a-rename)).

The builder's **Entries** tab filters by status, marks a submission
spam/reviewed individually or in bulk, and exports a CSV
(`/editor/forms/:id/entries/export.csv`, admin-gated, `?status=` filterable).
`:spam` rows are pruned after `spam_retention_days` (config, default 30) by a
nightly job. `:new`/`:reviewed` rows are kept until an admin deletes them,
unless the form or the site sets a retention
([Delete old entries automatically](#delete-old-entries-automatically)).

Marking an entry spam can also stop its mail. The notification and the
confirmation are sent by jobs that read the entry when they run
([Side effects](#side-effects)), so an entry you **Mark as spam**, or
delete, before its email is sent gets no notification and no confirmation.
**Mark as reviewed** cancels nothing. On a form that sends mail (it has a
notification address or the autoresponder on) and has entries, the
**Entries** tab says so above the list: *Marking an entry spam, or deleting
it, before its notification or confirmation email is sent cancels that
email.* An email already sent can't be called back.

A third-party provider (Akismet-style) plugs in as a `Kiln.Forms.SpamCheck`
module, declared from the plugin's `spam_checks/0` callback — see
`Kiln.Plugin`.

## Side effects

Each accepted submission that wasn't scored `:spam` (held submissions
included, above) optionally mails
`notify_email` the answers or only a link to them
([Choose what the notification contains](#choose-what-the-notification-contains);
Oban `:mail` queue, HTML-escaped), optionally autoresponds to
the submitter (below), and fires the `form.submitted` webhook event
(selectable per endpoint at `/editor/webhooks`) with `{form: slug, data: {...}}`; values are typed per the table under [Field types](#field-types), so a `checkboxes` answer is a list and a `number` or `rating` a number.
A file field's value is the file's name: no mail and no webhook carries the
file or a link to it (#2263).

The two mails are background jobs that carry the form's, site's and
submission's ids, never what the visitor typed (#2992). Each worker reads the
stored submission when it runs, through `FormSubmission`'s `:for_delivery`
read as the form pipeline's system actor, so the mail always shows the
submission as it is stored. That also means:

- A submission **deleted**, or **marked spam** on the Entries tab, before its
  job runs sends no notification and no confirmation. The job completes
  without sending.
- The notification goes to the form's `notify_email` as it is when the job
  runs, and none goes if it was cleared in the meantime (as before). What it
  contains is the form's choice at that moment too (#3826).
- A notification that holds only a link needs the site's own address. If the
  site can't be read, the job fails and retries.
- If the read is refused (the system actor lost its grant), the job fails and
  retries rather than treating the submission as deleted.
- An address on a **suppression list** is sent nothing (#3051). Before it
  sends, each worker asks the instance-wide list and the form's site's own
  about the address it is about to mail: the form's `notify_email` for the
  notification, the submitter's address for the autoresponder. A listed
  address is skipped: the job completes without sending, so it is not among
  the delivery failures on `/editor/mail` or `/editor/site-mail`.
- If a suppression list cannot be read, the job fails and retries rather
  than sending past it. Its stored error does not name the address.

A job usually runs within seconds of the submit, so these matter mostly when
mail is retrying after a failed delivery (up to five attempts over about 81
minutes). Jobs queued by v1.10 or earlier carry the submitted data
themselves. This release no longer reads them (#3445): such a job is
cancelled unsent and listed as a delivery failure on `/editor/mail` (platform
admins) and the site's `/editor/site-mail` (#3888), and its data is dropped
from the row. Upgrading from v1.10 or earlier, step through
a release from v1.11.0 to v1.15.1 first
([Releasing](releasing.md#rolling-back-past-form-mail-jobs-that-carry-ids)).
See [Job args retention](data-flows.md#job-args-retention).

**When a form's notifications stop arriving**, check whether the
`notify_email` address is suppressed. A relay that hard-bounced it once put
it on a list, and every notification since has been skipped. The instance-wide
list is under **Delivery health** on `/editor/mail` (platform admins); the
site's own is under **Delivery health** on `/editor/site-mail` (the site's
admins). **Remove** the entry once the mailbox works again. Each skipped
notification logs a warning that names the job, the form and the site, never
the address:

```text
form notification job 4182 not sent: form 5f0e2a7c-3b1d-4c8e-9a61-2d7b8e4f1c90's notify address is suppressed (org 0c4d6e2a-8b7f-4a19-b3e5-71f2c9d0a6b4); clear it on /editor/mail or /editor/site-mail
```

A skipped confirmation logs at info level, because the visitor typed that
address and a bounced one is the list doing its job:

```text
form autoresponder job 4183 not sent: the submitter's address is suppressed (form 5f0e2a7c-3b1d-4c8e-9a61-2d7b8e4f1c90, org 0c4d6e2a-8b7f-4a19-b3e5-71f2c9d0a6b4)
```

### Autoresponder (#468)

The builder's **Confirmations** tab can turn on a confirmation email back to
the *submitter* — separate from `notify_email`, which mails the admin.
It only ever fires when the form declares an `:email` field *and* the
submission filled one in (`KilnCMS.Forms.Autoresponder.eligible?/3` is the one
place that decides this, so the send path and the config-time validation
below can't drift on it); a `:spam`-scored submission is excluded the same as
`notify_email` and the webhook.

The confirmation goes to the **first `:email` field, in form order, that the
submission gave a value** (#2262). A field its condition hid has no value, so
it is passed over, and so is an optional one left blank: on a form with an
optional personal address and, shown only to business customers, a work
address, the confirmation goes to the personal address when it was given and
to the work address otherwise. Before
v1.14.0 only the form's first email field counted, so a blank first
email field meant no confirmation even when a later one was filled in. A
`[field:<name>]` token for a field its condition hid expands to nothing,
like a field left blank. On a form with a condition the **Confirmations** tab
says so: *A field its condition hid leaves its token blank. The confirmation
goes to the first email field that was shown and filled in.*

It is asked twice: when the submission is accepted, so a submission with no
one to confirm queues no job, and again when the job runs, against the form
and its fields as they are then (#2992). So a confirmation is not sent if,
between the submit and the job, the autoresponder was switched off, or the
`:email` field was deleted or renamed (the stored submission keeps the old
field name, so it no longer has a value under the new one). It goes to the
address stored in the submission, never one carried in the job, and only to
the one its [sending limits](#how-often-an-autoresponder-is-sent) were counted
for: if the form's first email field is another one by then, or the value under
it is not an address, nothing is sent.

Subject and body are `Kiln.Tokens` patterns using the same `[token]` bracket
syntax as slug/alias patterns (`KilnCMS.Slug.Pattern`), not `{{field}}`
mustache — one substitution syntax across the app. Available tokens are
`[form-name]` and `[field:<name>]` for each field whose answer may be repeated
([Answers the autoresponder may repeat](#answers-the-autoresponder-may-repeat));
the tab lists them live as a hint. Under that list the tab says what the **Fields** tab does to
those tokens: *Renaming a field updates its token here; a field used here
can't be deleted while confirmations are on.* (See
[Autoresponder tokens follow a rename](#autoresponder-tokens-follow-a-rename)
and [Delete a field the autoresponder uses](#delete-a-field-the-autoresponder-uses).)
The body is HTML (values are escaped); the subject is a mail
header (values are not — HTML in a subject would just show as literal tags).
Saving with the toggle on requires a non-blank subject and body, both
referencing only tokens the form currently has; saving with it off skips both
checks, so a draft template — even one written against a field you haven't
added yet — never blocks an unrelated save.

The template follows the form's fields (#2343). Renaming a field rewrites its
exact `[field:<old>]` tokens to `[field:<new>]`, enabled or not, in the
rename's own transaction (`KilnCMS.CMS.Changes.RewriteAutoresponderTokens` on
`FormField`'s `:update`); that write skips the token check above, so a stale
token from an earlier delete cannot refuse the rename of another field.
Deleting a field, or moving it to another form, is refused while the
autoresponder is on and uses its token
(`KilnCMS.CMS.Validations.AutoresponderFieldInUse`). Both live on the resource,
so every writer of `FormField` gets them, not only the builder. See
[Autoresponder tokens follow a rename](#autoresponder-tokens-follow-a-rename)
and [Delete a field the autoresponder uses](#delete-a-field-the-autoresponder-uses).

### Answers the autoresponder may repeat

Text a visitor typed is not repeated in the automatic reply. Anyone can enter
any address in a form, so a reply that repeated typed text could be used to
send a message of the visitor's own to somebody else, from your site. Only
answers whose content Kiln itself limits have a token:

| Field type | In the confirmation |
| --- | --- |
| Dropdown, radio buttons, checkbox group | The chosen options, as written in the field's **Options** |
| Number, Number (range), rating | The number, up to 15 digits before the decimal point and 32 characters in all; a longer one is left empty |
| Checkbox | `true` or `false` |
| Date, time, date and time | As stored, such as `2026-12-01T14:30` |
| Email | The form's **first** email field only, only when the confirmation goes to that address, and only when the part before the `@` is at most 64 letters, digits, dots, underscores and hyphens |
| Single line text, paragraph text, phone, web address, hidden field, file upload, any other email field | Never: no token |

An address such as `ada+news@example.com` still gets its confirmation, with
nothing where the token is. Many mail providers deliver `ada+anything@` to
`ada`, so what follows a `+`, or another symbol, may be text for somebody else.

A field type added by a later release has no token until that release says it
may be repeated (`KilnCMS.Forms.Autoresponder.echoable?/2`).

The rule holds twice. The **Confirmations** tab refuses to save a token that
isn't allowed while the autoresponder is on. When the email is sent, such a
token is left empty whatever the saved template holds, and an allowed field's
stored answer is checked against the field as it is then: an answer that is
no longer one of the options, or a word left from when the field took text, is
left empty too.

A change to the form's fields that would empty a token the confirmation uses
is refused while the autoresponder is on: a new type the email can't repeat,
or another email field placed before the first one, by adding, retyping,
renaming or dragging a field. The message says *the autoresponder uses
[field:email], and only the form's first email field is filled in there: remove
it from the Confirmations template first*. After a refused drag the preview goes
back to the saved order.

**A template saved by an older release** may still hold a token for typed
text, such as `Thanks, [field:name]!`. Its confirmations still go out, with
nothing where the token is (`Thanks, !`). To find and fix them (admin role):

1. Open **Forms** (`/editor/forms`) and click a form that sends confirmations.
2. Open the **Confirmations** tab. If the saved template holds such a token,
   a warning under **Body** says *The saved subject or body uses
   [field:name]. Kiln now leaves that empty in the email. Remove it and save.*
3. Reword the **Subject** and **Body** without the token and click **Save**.
   The warning goes.

To greet people without their name, write *Thank you for getting in touch.*
What a visitor wrote is still in the form's entries, the notification email
and the `form.submitted` webhook.

### How often an autoresponder is sent

Anyone can type any address into a public form, so the confirmation has
limits of its own. Each address gets, per site and shared by every form on
the site:

- at most **one autoresponder per ten minutes**, and
- at most **five a day**.

These two are fixed. Past them, autoresponders count against two hourly
ceilings (`KilnCMS.Mail.AnonymousCeiling`, purpose `:form_autoresponder`):

| Ceiling | Default | Set with |
|---------|---------|----------|
| Per site, an hour | 300 | `KILN_ANONYMOUS_MAIL_SITE_HOURLY` |
| Across every site, an hour | 10,000 | `KILN_ANONYMOUS_MAIL_INSTANCE_HOURLY` |

The same variables size the newsletter's confirmation ceilings, but the two
are counted separately: a busy contact form never uses up newsletter
confirmations, or the other way round
([Hourly ceilings on confirmation mail](newsletter.md#hourly-ceilings-on-confirmation-mail)).

An address is the mailbox, not its spelling: case, a `+tag`, a trailing dot
on the domain and, for `gmail.com` and `googlemail.com`, dots before the `@`
are ignored, so `Jo.Doe+form@googlemail.com` and `jodoe@gmail.com` share one
budget. The submission stores the address as it was typed.

**What a limit withholds.** Only the autoresponder. The submission is stored,
the notification to `notify_email`, the `form.submitted` webhook and an
experiment's conversion go ahead as usual, and the visitor sees the same
answer. A submission scored or held as spam is never autoresponded, so it
counts against nothing. When a ceiling withholds the mail, the address's own
ten-minute and day units are handed back.

The windows are fixed: the ten minutes and the day line up with the
database's clock, and the hourly ceilings turn on the clock hour. A full
ceiling withholds every autoresponder it covers, a real visitor's included,
until the hour turns, and the deployment-wide pool is shared by every site.
When the database cannot be reached the counts are kept on each node.

**What an operator sees.** Nothing in the form builder. Each withheld
autoresponder emits `[:kiln_cms, :anonymous_mail, :withheld]`
([Mail withheld from anonymous requests](observability.md#mail-withheld-from-anonymous-requests)).
An address over its own budget is logged without the address, at `info` for
the ten minutes and `warning` for the day ("Withheld a form autoresponder:
…"). A full ceiling logs a warning with the site's id, at most once a minute
per node:

```text
Withheld a form autoresponder mail from site 0c4d6e2a-8b7f-4a19-b3e5-71f2c9d0a6b4: the per-site ceiling of 300 an hour is reached. Further mail of this kind is withheld until the hour turns; this is logged at most once a minute.
```

If a site's own traffic sends more autoresponders an hour than that, raise
`KILN_ANONYMOUS_MAIL_SITE_HOURLY`
([environment variables](environment-variables.md#mail-a-visitor-can-make-kiln-send)).
