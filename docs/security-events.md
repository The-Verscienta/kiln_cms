# The security log

The security log is a per-site record of security-sensitive events: who signed
in, who was locked out, who added a second factor or a passkey, who was given a
role, who made or revoked an API key, and who changed the site's sign-in or
other settings (#2241). Use it to answer "who did this, and from where?" after
the fact, and to hand an auditor a file.

Some of these events also raise a [security alert](security-alerts.md): a bell
notification and an email to the site's admins, or to the platform admins, as
it happens.

It is for administrators only, it belongs to one site (organization), and it
cannot be edited: no person, an admin included, can create, change or delete an
event. Events leave the log in exactly two ways, both automatic: the retention
prune and the erasure of a person's account.

Events about the installation as a whole rather than one site, such as a
canceled backup, are not in any site's log: they go to the
[instance log](#the-instance-log), which only platform admins can read (#2541).

## Read the log

You need the admin role on the site. Editors and viewers do not see the page
and are refused if they open its address.

1. Open **Security log** under **Organization** in the console sidebar, or go to
   `/editor/security-log`.
2. Read the table, newest first: **Time**, **Event**, **Who**, **Target**,
   **IP address** and **Browser**. Failed sign-ins, lockouts, refused unlock
   links, a rotated API key used again, a request from a blocked address, an
   API key over a rate limit and an API key refused outside its networks are
   marked with a warning badge. Under a
   sign-in or a failed one, a small line names the second factor it dealt
   with, and under a content export a small line says what was downloaded
   (see below). **Load more** fetches the next 50.
3. To narrow it, use the filters above the table and select **Apply**:
   - **Event**: one event type (the list below), or **All events**.
   - **Who (email)**: the address of the person who acted. It matches only
     addresses already in this site's log (see "What the page will not tell
     you"). If none matches you see "No member of this site has that email
     address." and an empty list.
   - **From (UTC)** and **To (UTC)**: whole days, both included.

   **Clear** removes the filters. The filters are in the page address, so you
   can bookmark or share a filtered view with another admin.

The extra detail an event stores (the `metadata` in the table below, such as a
sign-in method or an API key's name) is shown under the event's badge (#2843),
one labeled line per key, for example `Via: the server operator` and
`Change: weakened` under **Two-step sign-in requirement changed**. It is also
the last column of the CSV (see [Download the log as CSV](#download-the-log-as-csv)).

- Only the keys the event's type may carry in this release are shown (the
  `metadata` keys column below). A key an older release stored and no longer
  allows, or any detail of a type this release does not know, is not shown.
- Values are shown as text, never as markup, and at most 200 characters.
- `via`, `change` and `level` values this release knows, and an
  `ip_block_refused` event's `source: scanner_guard`, are translated (for
  `second_factor_policy_changed`, `via: console` reads "the server operator",
  the release command, and `via: admin` reads "an admin"); `true` and `false`
  read **Yes** and **No**. Any other value is shown as stored.
- Three more are translated for the types they belong to (#3943):
  - `required_for` and `previous_required_for` on
    `second_factor_policy_changed` read as the choices on the two-step
    sign-in settings page: **Off**, **Administrators**, **Editors and
    administrators**, **Everyone**. That page takes its wording from the log,
    so the two always agree.
  - `state` on `admin_allowlist_changed` and `admin_allowlist_confirmed`:
    "on", "off", "new list waiting for confirmation" (`pending`), "new
    list discarded" (`discarded`) and "new list lapsed unconfirmed"
    (`lapsed`). A `form_entries_exported` event's `state`
    is the status its download was filtered by, and is shown as stored.
  - `surface` on `api_key_network_refused`: "API" (`api`), "key rotation"
    (`rotate`) and "live preview connection" (`bridge`). Other types'
    surfaces are shown as stored.
- Every key has a label of its own. `requeued` reads **Waiting again**,
  `expired` reads **Turned away by the expiry**, and a downloaded form file's
  `entry_id` and `file_id` read **Entry ID** and **File ID**.
- An `ip_block_refused` event's `rule` is shown in full, like the row's IP
  address. Only an alert, which leaves the site, masks it.

Three kinds of event have their detail written as a sentence instead, and
those keys are not repeated in the list:

- Under a sign-in or a refused one: which second factor it passed, or which
  one the refused attempt came through ("Authenticator app", "Passkey" or
  "Recovery code"; "Second step at the single sign-on provider" for a sign-in
  the operator's provider's second step let in). See `second_factor` under
  [What is recorded](#what-is-recorded).
- Under **Content exported**: the format, the content type (or "all types"),
  the rows written, "selection of N" for an **Export selected** download,
  "private fields included" when a private field was among the columns
  written, how the download ended unless it finished, and the field columns,
  for example
  `CSV · product · 214 rows · private fields included · columns: price,cost`.
  See [Find who exported private fields](#find-who-exported-private-fields).
- Under **Sign-in unlock link refused**: why the link was refused (#2511).
  Hover over the line, or read it with a screen reader, for what it means:

  | Line | Tooltip | `reason` |
  |---|---|---|
  | Not a valid link | The link was made up, damaged in transit, or is not an unlock link. Nothing was lifted. | `invalid` |
  | Link expired | The link was opened after it expired. The person can ask for a new one. | `expired` |
  | Link already used | The link was redeemed before, or a password change or reset cancelled it. A mail scanner clicking through can look like this too. | `used` |
  | Opened on another site | The link was asked for on a different site and opened here. It is not used up, and still works on its own site. | `wrong_site` |
  | Account changed | The account's email address changed, or the account was erased, after the link was sent. | `account_changed` |
  | Couldn't lift the pause | The link was valid, but the sign-in counters could not be reached. The link is not used up; the person can try it again. | `unavailable` |

  A `reason` a later release adds shows no line of its own; it is listed
  with the rest of the metadata, as stored (`Reason: …`).

A two-step reset done on the server (`second_factor_reset` with
`via: release`) says so in its label, so `via` is not listed under it either.

### What the page will not tell you

The **Who** filter looks only in this site's own log, as you. It never searches
the accounts table or another site, so it cannot be used to find out whether an
address has an account. A person who has no event yet cannot be filtered on,
and neither can one whose account was erased (their label is gone).

A failed sign-in for an address that has no account records no email at all:
the row shows an empty **Who**. The log would otherwise confirm which addresses
exist.

### Find who exported private fields

Every content-list download (**Export** on **Content**, see
[Export the content list as CSV or JSON](extending-content.md#export-the-content-list-as-csv-or-json))
leaves a **Content exported** entry, so you can answer "who downloaded the
private fields last month?" from this page (#2377). You need the admin role;
the editor who made the download cannot read the entry.

1. Open **Security log** (`/editor/security-log`).
2. Under **Event**, choose **Content exported**. Set **From (UTC)** and **To
   (UTC)** to the period you are asking about, and select **Apply**. The table
   now lists only content downloads, newest first.
3. Read the line under each entry's badge. An entry whose line contains
   **private fields included** is a download whose file held at least one
   private field; the `columns:` part names the field columns it held. **Who**
   is the person, **IP address** and **Browser** are where they downloaded
   from.

For example, `CSV · product · 214 rows · private fields included · columns:
price,cost` is a finished CSV download of 214 `product` rows. A download that
did not finish says how it ended instead: **download stopped by the browser**,
**stopped at the time limit**, **stopped at the row limit** or **stopped by an
error**, with the rows that had been sent by then. When the column names do
not fit, the line ends `and N more`.

There is no filter on what the line says, so read down the filtered list. The
entries are kept for the site's retention period like every other event (see
[Set how long events are kept](#set-how-long-events-are-kept)); an export older
than that is gone. The downloaded **CSV** of the log carries the same details in
its `metadata` column, as JSON (`{"columns":"price,cost","format":"csv",…}`),
so you can filter the file on `"include_private":true`.

Things to know when reading it:

- **private fields included** means a private field was among the columns
  actually written, not only that **Include private fields** was ticked: a
  download that asked for them (`private=1`) but had none to add (no private
  field among the saved columns, a role that cannot see them, or **all
  types**, which has no field columns) does not say it. The `columns:` part
  is the list of what was in the file.
- An entry is written when the download ends. A download refused before it
  started (no editor role, a type you cannot author, a bad selection, over the
  row cap, over the rate limit) and a `HEAD` request leave no entry, because
  no content left the server. See [Not recorded, and why](#not-recorded-and-why).
- Each download is one entry, so a script or person exporting often fills the
  log with them. They count toward the row cap of the log's own CSV download
  below; narrow the dates or choose one **Event** type if that download is
  refused as too large.

## Download the log as CSV

1. On **Security log**, set the filters you want.
2. Select **Download CSV**. The file is `security-log-<date>.csv`.

The file holds what the page shows for the same filters, with these columns:
`time` (ISO 8601, UTC), `type`, `actor` (the email), `target_type`,
`target_id`, `ip`, `user_agent`, `metadata`. It opens in a spreadsheet with a
byte-order mark so non-ASCII characters survive.

`metadata` (#2843) is the event's detail as a JSON object, with keys in
alphabetical order, or `{}` when it has none, for example
`{"change":"weakened","required_for":"off","via":"console"}`. It holds the
same keys the page lists, filtered the same way (only the keys the type may
carry in this release, values at most 200 characters), but every one of
them, the ones the page writes as a sentence included, and values as stored
rather than translated. It is the last column, so a script that reads the
earlier columns by position keeps working; one that expects exactly seven
columns needs updating.

The export is bounded like the content-list export: at most the same number of
rows (10,000 by default; `config :kiln_cms, :content_export, max_rows:`), and a
rate limit per person. A log with more matching rows is not silently cut short;
the request is refused with `413 Payload Too Large` and
`{"error": "too_many_rows", ...}`. Narrow it with **From** and **To** and try
again. Downloads count too: each content-list download is a **Content exported** row,
and each download of this log a **Security log exported** one (#4042),
so a site that exports often reaches the cap sooner. The **Event** filter takes
one type, not "all but exports", so narrow the dates or download one event
type at a time. Cells starting with `=`, `+`, `-`, `@`, a tab or a carriage return are
prefixed with `'`, so a hostile user agent or display name cannot run as a
spreadsheet formula.

Responses other than the file:

| Status | Meaning |
|---|---|
| `403` `{"error": "admin_required"}` | You are not an admin on this site, or not signed in. |
| `413` `{"error": "too_many_rows"}` | More rows match than the cap. Narrow the date range. |
| `429` | You used up the export rate limit. Wait for `retry-after`. |

## Set how long events are kept

You need to be an admin on the site. On the same page, under **Retention**:

1. Type a whole number in **Keep events for (days)**: `0` keeps events
   forever; any other value must be at least the server's minimum (90 days
   unless the operator changed it) and at most 36500. The hint under the field
   gives the minimum in force: "0 keeps them forever; otherwise at least 90
   days."
2. Select **Save**. You see "Retention saved." and the sentence above the form
   reads "Events are deleted N days after they happen." If the new window is
   shorter than the old one, the message is "Retention saved. The site's
   administrators were notified." instead (see
   [Shortening the window notifies the admins](#shortening-the-window-notifies-the-admins)).

The default is **365 days**, and a site that never saved a value gets it. A
value below the minimum, above 36500 or not a whole number shows "Enter 0, or
a whole number of days from 90 to 36500." with the minimum in force.

### Minimum retention

The minimum is the operator's, `KILN_SECURITY_LOG_MIN_RETENTION_DAYS`
([environment-variables.md](environment-variables.md), 90 when unset). No
account can save a window below it from the console or any other path,
platform admins included, and no page lowers it. The prune job never deletes
an event younger than it, whatever a site's setting says.

A site that saved a window below the minimum before it applied keeps events
for the minimum. The page shows the window in force ("Events are deleted 90
days after they happen.") and, under it, "This site's setting of 30 days is
below the server's minimum of 90 days; events are kept 90 days." The field
shows the window in force, so **Save** with it unchanged stores the minimum;
the stored value below it cannot be saved again. If the operator raises the minimum above 365, a site that never saved
a value keeps events for the minimum.

### Shortening the window notifies the admins

Every save, and every reset of the window to the default
(`CMS.reset_site_security_log`, which no page offers), records
`security_log_retention_changed` in the log (see
[What is recorded](#what-is-recorded)). A save that shortens the window in
force, such as 365 to 90 or forever (`0`) to 400, also sends a notice that no
setting or mute turns off:

- the site's member admins (the platform admins when it has none) get it by
  bell and email, and the site's webhooks subscribed to
  `security.alerts_silenced` get it too;
- when the site has member admins of its own, every platform admin also gets
  a platform notice naming the site.

The email's subject is "The security log on *site* now keeps events for less
time", and it gives both windows and links to the site's **Security log**.
The notices are written with the save: if they cannot be written, the save is
refused with "The retention window could not be saved." and nothing changes.
Lengthening the window, or saving it unchanged, notifies nobody. See
[Silencing notices](security-alerts.md#silencing-notices).

**Retention 0 keeps raw IP addresses and browser details of everyone who signs
in indefinitely.** The page says so in a warning while the value is 0. Keep 0
only if you have a documented reason; the raw address is personal data (see
"Privacy" below).

A daily job deletes events older than the window, in batches. It runs at
`20 3 * * *` (03:20 UTC) unless you change it with `KILN_SECURITY_LOG_PRUNE_CRON`
([environment-variables.md](environment-variables.md), under the schedules table).
Shortening the window deletes the older events at the next run, and that cannot
be undone. If the retention setting cannot be read at that moment the site is
skipped, so a fault never deletes on a window nobody confirmed.

## The instance log

Some events are about the whole installation, not one site: today, a platform
admin canceling a backup (`backup_canceled`), creating, changing or
deleting an in-app backup schedule (`backup_schedule_created`,
`backup_schedule_changed`, `backup_schedule_deleted`; part of #2219),
adding, changing, deleting or testing a backup destination
(`backup_destination_created`, `backup_destination_changed`,
`backup_destination_deleted`, `backup_destination_tested`; #2220), letting
a destination's retention delete another backup directory's backups
(`backup_destination_adoptions_changed`), trusting
an SFTP backup server's host key (`backup_destination_host_key_trusted`;
#2222), an SFTP backup server presenting a key other than the trusted one
(`backup_destination_host_key_mismatch`; #2222, with no person behind it; it raises a security alert), a platform
admin downloading one of a backup's files (`backup_downloaded`; part of
#2225), a rescan for backups that aren't in history (`backup_rescanned`;
#3838, with no actor when it was run on the server), a platform admin releasing a backup held before an editor operation
(`backup_hold_released`; #2228), a platform admin changing the platform's security alerts
(`platform_alerts_changed`), a platform admin signing everyone out on
every site (`all_sessions_revoked_everywhere`; #2491), and a platform admin
approving an account held after a database restore
(`restore_hold_approved`), a platform admin resetting a person's two-step
sign-in (`second_factor_reset`; #2536, which is also written to the site's
log; done on the server it has no actor, #3844), failed password sign-ins across many accounts of the installation
(`sign_in_velocity_exceeded`, with no person behind it), a platform admin
downloading this log as CSV (`security_log_exported`; #4042), the three
events of the [updater's credential](#one-button-upgrades)
(`updater_credential_minted`, `updater_credential_revoked`,
`updater_credential_network_refused`), a [provenance signing
key](#provenance-signing-keys) rotated or a retired one deleted
(`provenance_key_rotated`, `provenance_key_forgotten`; #3829, with no person
when it was done from a shell on the server) or the stored RSA one accepted
(`provenance_key_trusted`, from a shell only), and the six
events of a [one-button upgrade](#one-button-upgrades): a platform admin
asking for one or withdrawing the request (`upgrade_requested`,
`upgrade_request_cancelled`), and, with no person behind them, the updater
claiming the request, a report closing it, its time running out and a report
arriving (`upgrade_request_claimed`, `upgrade_request_closed`,
`upgrade_request_expired`, `upgrade_report_received`). A site's log is readable by that
site's admins, who need not be platform admins, so these go to a separate
**instance security log** instead (#2541).

**Who can read it.** Platform admins only: an account whose own role is admin,
or one holding a temporary platform admin grant (which reads the whole log,
older events included, until it expires). A site admin, the default site's
included, cannot open the page or download the CSV, and the log's rows never
appear in any site's log.

To read it:

1. Open **Security log**, then select **Instance log** at the top (the button is
   there for platform admins only), or go to `/editor/instance-security-log`.
   The **Backups** page links to it too.
2. The table, filters (**Event**, **Who (email)**, **From (UTC)**, **To (UTC)**),
   **Load more** and **Download CSV** work as on a site's log. **Who** matches
   only addresses already in the instance log; if none matches you see "No one
   with that email address is in this log."
3. The CSV is `instance-security-log-<date>.csv`, from
   `GET /editor/instance-security-log/export.csv`, with the same columns, rate
   limit and row cap as a site's.

**While the console shares an origin.** With `KILN_CONSOLE_HOST` unset and
more than one organization (or while a server can't tell how many there are),
every site's injected head and footer HTML runs on the console's origin, so
the page shows no events and no filters, only a note saying so, and the CSV
answers `403` `console_shares_origin`. Set `KILN_CONSOLE_HOST` to read it
again ([code-injection.md](code-injection.md),
[backups.md](backups.md#while-the-console-shares-an-origin)).

If you are not a platform admin, the page sends you to the access-denied page
and the CSV answers `403`. If your temporary platform role ends while the page
is open, the page goes there by itself
([what happens to an open page](account-administration.md#what-happens-to-an-open-page-when-a-temporary-role-ends)).

**Retention.** The instance log has no site, so no site's retention setting
applies. It keeps events for `KILN_INSTANCE_SECURITY_LOG_RETENTION_DAYS` days
(default 365; `0` keeps them forever, raw IP addresses included), set in the
environment ([environment-variables.md](environment-variables.md)). The page
shows the window. The same daily job (`KILN_SECURITY_LOG_PRUNE_CRON`) prunes it,
before the sites.

**Events recorded before this log existed.** Until #2541, `backup_canceled`
went to the default site's log. The migration
`20261110235044_add_instance_security_events` moves those rows (same id, time,
person and details) to the instance log, so the default site's admins no longer
see them.

**Not here yet.** A few other events are about an account's platform role or
the installation's API keys but are still written to a site's log: a platform
role granted, raised or removed (`role_granted`, `role_revoked` and
`elevation_granted` with `level` `platform`, in the log of the site the
platform admin was viewing), and `api_key_reuse_detected` and
`api_key_rate_limited` for a key whose owner has no single site (the default
site's). When that owner's memberships can't be read, the event is in no site's
log: the server log has an error naming the key by its id, and a reuse is
mailed to the platform admins directly. See "Which site's log" below.

Two instance events raise a [security alert](security-alerts.md):
`backup_destination_host_key_mismatch`, as the platform alert
`backup_host_key_changed`, and `sign_in_velocity_exceeded`, as the platform
alert [`sign_in_velocity`](security-alerts.md#failed-sign-ins-across-many-accounts). A platform notice is not an alert: the platform
notices sent for `platform_alerts_changed` (when it turns a kind off) and
`all_sessions_revoked_everywhere` are written by the act itself, beside its
event ([Platform notices](security-alerts.md#platform-notices)).

## What is recorded

Every type below goes to a site's log except `backup_canceled`, the three
`backup_schedule_*` types, the `backup_destination_*` types,
`backup_downloaded`, `backup_rescanned`, `backup_hold_released`,
`platform_alerts_changed`,
`all_sessions_revoked_everywhere`, `restore_hold_approved`,
`sign_in_velocity_exceeded`, the three `updater_credential_*` types, the three
`provenance_key_*` types and the six `upgrade_*` types, which go to the
[instance log](#the-instance-log). `second_factor_reset` goes to both: the
log of the site whose console it was done on, and the instance log.
`security_log_exported` goes to the log that was downloaded.

Every event has a time, a type, the person who acted (an email snapshot and
their id, only for a known account), an optional target (a user, an API key, a
setting), the IP address and the user agent of the request, and a short
allowlisted `metadata` map. No metadata ever holds a password, a key, a token,
a setting's value or an email address. Values are capped at 200 characters and
a type may carry only the keys below; anything else is dropped.

| Type (CSV `type`) | Label on the page | Written when | `metadata` keys |
|---|---|---|---|
| `sign_in` | Sign-in | A sign-in completed, every factor passed | `method`, `second_factor` |
| `sign_in_failed` | Failed sign-in | A wrong password, a wrong second-factor code or a passkey refused at the code prompt, or a password sign-in refused by [human verification](human-verification.md) (a token that did not pass, or the provider down past the point where sign-ins are let through). Sampled: see below. Also an administrator's correct password refused at sign-in because it is in a known breach and a site they administer [checks at sign-in](account-administration.md#check-administrator-passwords-at-sign-in) under Block (reason `breached_password`): not sampled, and written to that site's log, or to the request's site when the deciding sites can't be read (#3438). Also, with reason `restore_held`, an account [held after a restore](account-administration.md#approve-accounts-held-after-a-restore) that got past its first factor at the browser or headless sign-in: a backstop that a door missed the hold, since each door refuses a held account first, as for an unknown address. Sampled | `method`, `reason`, `second_factor` |
| `sign_in_locked` | Sign-in locked out | A throttle refused an attempt. First refusal per subject and scope each 15 minutes | `method`, `scope` |
| `second_factor_enrolled` | Second factor added | An authenticator app was confirmed | `kind`, `proof` (see below) |
| `second_factor_removed` | Second factor removed | Two-factor sign-in was turned off, or removed when an invitation, a password reset or a magic link took over an unconfirmed account (see below) | `kind`, `via` |
| `recovery_code_used` | Recovery code used | A recovery code was spent at the code prompt | `remaining` |
| `passkey_added` | Passkey added | A passkey was registered | `name`, `proof` (see below) |
| `passkey_removed` | Passkey removed | A passkey was deleted, by its owner or an admin, or when an invitation, a password reset or a magic link took over an unconfirmed account | `name`, `via` |
| `second_factor_reset` | Two-step sign-in reset by an admin | A standing platform admin [reset a person's two-step sign-in](account-administration.md#reset-two-step-sign-in-for-someone-else) from `/editor/accounts` (#2536): their authenticator app, recovery codes and every passkey removed and every session ended, in one step. In the log of the site whose console it was done on, which the person belongs to, and also in the [instance log](#the-instance-log). No `passkey_removed` or `second_factor_removed` is written beside it. Raises the site's `two_factor_disabled` alert. The person is the admin; the target is the account (target type `user`). Or done on the server with `KilnCMS.Release.reset_second_factor/2` (#3844, the only way for a platform admin's account): then there is no person, `via` is `release`, it is in the log of every site the account belongs to (a legacy account with no membership: the default site) and in the instance log, and its alert says it was reset on the server | `totp` (1 when the authenticator app was on, else 0), `recovery_codes` (how many unused codes were deleted), `passkeys` (how many passkeys were deleted), `via` (`release` when done on the server; absent from the console) |
| `role_granted` | Role granted | A membership was created, or a role was raised | `role`, `previous_role`, `level`, `via` |
| `role_revoked` | Role revoked | A role was lowered, a membership removed, a temporary elevation ended early, or a live temporary admin grant replaced by a lower one | `role`, `level`, `change` |
| `audiences_changed` | Audiences changed | A member's audiences on the site changed, granting or removing gated access (#3395): an admin's save on the audiences panel, a membership edit, a new membership with audiences, or the billing recompute of a paid membership. Never written when the set came out as it was, nor by erasure. The person is the admin (none for the billing recompute); the target is the account (target type `user`). Raises no security alert | `added`, `removed`, `audiences`, `previous_audiences`, `via` (see below) |
| `member_invited` | Member invited | An admin invited an address to the site, or resent an invitation | `role`, `resent` |
| `invitation_revoked` | Invitation revoked | An admin revoked a pending invitation, or changed the tier or custom role of the person it names, or removed them, or added the address directly, which retires it | `role` |
| `invitation_accepted` | Invitation accepted | Someone accepted an invitation to the site, whatever it changed: recorded beside the `role_granted` or `registration_approved` of the membership, and on its own when they already held the invited tier or a higher one. The person is the invitee | `outcome`, `role`, `via`, `custom_role` |
| `elevation_granted` | Temporary elevation granted | A time-boxed role was granted | `role`, `minutes`, `level`, `via` |
| `api_key_created` | API key created | A key was minted, or a draft-write key was rotated into a new one | `name`, `scope`, `via`, `live_writes`, `cidrs` |
| `api_key_revoked` | API key revoked | A key was revoked by an admin, or when an invitation took over its unconfirmed account (a repeat revoke records nothing) | `name` |
| `api_key_live_write` | Live change made with an API key | An API key created or changed a tag, category or tag group, or created, changed or deleted a payload link (`ContentLink`), on any surface: these are public the moment they commit. Every key, with or without [Live writes](mcp.md#live-writes); a person's own write in the console is not recorded. The person is the key's owner; the target is the record (target type `tag`, `category`, `tag_group` or `content_link`). Raises no security alert. See [API key live writes](#api-key-live-writes) | `key_id`, `key_name`, `surface`, `action`, `from_name`, `to_name`, `from_slug`, `to_slug`, `source_state`, `from_label`, `to_label` |
| `sso_config_changed` | Single sign-on changed | The site's identity provider or a verified SSO domain was saved, verified or removed | `provider`, `change` |
| `org_setting_changed` | Site setting changed | Any other site-level setting, or a blocked-address rule, was saved or removed. Also an admin's **Rename the key in these N entries too** in the form builder (#2344), with `setting` `form_entries` and the form as target, written only when an entry was renamed; never an entry's values | `setting` (the field-definition import adds `created`, `updated`, `deleted`, `prune`, `data_loss`; the form entries key rename adds `updated`, the number of entries renamed, and `from` and `to`, the form field's old and new machine name (#3800)) |
| `security_log_retention_changed` | Security log retention changed | The site's security log retention window was saved or reset to the default, by an admin or with no actor (the server). Every write, an unchanged one included. One that shortens the window in force also sends a notice ([Shortening the window notifies the admins](#shortening-the-window-notifies-the-admins)). The target is the site's retention setting (`site_security_log`) | `days`, `previous_days`, `effective_days`, `previous_effective_days`, `change`, `via` |
| `ip_auto_blocked` | Address blocked automatically | The [scanner guard](ip-blocking.md#block-scanners-automatically) temporarily blocked an address for racking up 404s or probing bait paths. The address is the event's IP; there is no acting person | `reason`, `count`, `window_minutes`, `block_minutes`, `fetch_metadata` (see below) |
| `session_idle_expired` | Signed out after inactivity | A browser session (with its remember-me cookie) was signed out by the site's [idle timeout](account-administration.md#sign-people-out-when-idle). The person is the account signed out | `timeout_minutes`, `tier`, `surface` |
| `socket_session_ended` | Signed-out socket closed | A `/ws/gql` subscription socket was closed by the periodic re-check because the bearer JWT it opened with is no longer a live sign-in — revoked, deleted or expired, with no idle timeout involved. The person is the account the ended sign-in belonged to; the target is the session (target type `session`, no target id). Sampled: see below | `surface` |
| `all_sessions_revoked` | Everyone signed out | An admin used [Sign out everyone](account-administration.md#sign-everyone-out); the target is the site (target type `organization`) | `count`, `except_self` |
| `all_sessions_revoked_by_platform` | Everyone signed out on every site | A platform admin's [Sign everyone out on every site](account-administration.md#sign-everyone-out-on-every-site) reached this site: something signed out was bound to it (#3487). One per site reached, written after the sign-out commits, best effort. No person, no IP address and no user agent: who ran it is in the [instance log](#the-instance-log)'s `all_sessions_revoked_everywhere`, which only platform admins read. The target is the site (target type `organization`). Raises no security alert | `count` (this site's browser sessions and app tokens signed out; `0` when only a remember-me cookie or a two-factor hold was) |
| `admin_access_refused` | Refused outside the admin allowlist | A request, page connection or collaboration connect from an address the site's [admin allowlist](admin-allowlist.md) does not list was refused. No person (the gate runs before anyone is known); the address is the event's IP. Sampled: see below | `surface` |
| `admin_allowlist_changed` | Admin allowlist changed | An admin saved the site's [admin allowlist](admin-allowlist.md), including turning it off, or a list waiting for confirmation lapsed (no person). The target is the list (target type `site_admin_allowlist`) | `state`, `count`, `added`, `removed`, `sign_in` |
| `admin_allowlist_confirmed` | Admin allowlist confirmed | An admin confirmed a list that was waiting for confirmation, from an address it admits, and it now applies ([admin-allowlist.md](admin-allowlist.md#confirming-a-change-that-narrows-the-list)). The person is the confirming admin, who may not be the one who saved it. The target is the list (target type `site_admin_allowlist`) | `state`, `count`, `added`, `removed`, `sign_in` |
| `admin_allowlist_overridden` | Admin allowlist changed from the server | An operator widened or cleared the list with [`KilnCMS.Release.admin_allowlist/1`](admin-allowlist.md#recovering-from-a-lock-out). No person and no IP address; the target is the site (target type `organization`) | `change`, `count` |
| `sign_in_unlock_requested` | Sign-in unlock link sent | An [unlock link](account-administration.md#lift-a-sign-in-pause-by-email) was mailed to a paused account, asked for on `/sign-in/unlock` or through [`POST /api/auth/recovery`](api.md#start-an-account-recovery-from-your-app). Only once the mail is queued: a request that sends nothing records nothing. The person is the account mailed | `surface` |
| `sign_in_unlocked` | Sign-in pause lifted by email | An unlock link was redeemed and the account's sign-in pause cleared. The person is the account | `was_locked` |
| `sign_in_unlock_refused` | Sign-in unlock link refused | An unlock link was not redeemed. The person is named only when the link's signature verified and the account belongs to this site. Sampled: see below | `reason` |
| `sign_in_pause_lifted` | Sign-in pause lifted by an admin | A platform admin [lifted an account's sign-in pause](account-administration.md#lift-a-sign-in-pause-for-someone) from `/editor/accounts` (#2511), in the log of the site whose console it was done on, which the account belongs to. Recorded whether or not the account was paused. The person is the admin; the target is the account (target type `user`) | `was_locked` |
| `member_registered` | Signed up on this site | Someone became a viewer of the site by themselves: a password sign-up on a site that needs no approval, or an account with no membership there, new or not, that came in through the site's own single sign-on ([ADR 0118](decisions/0118-a-self-registration-belongs-to-the-site-it-was-made-on.md)). Not a `role_granted`, since nobody granted anything. No acting person (the registration's own system write); the target is the account. Raises no alert | `method` |
| `registration_queued` | Registration awaiting approval | A password sign-up on a site that [requires approval](account-administration.md#approving-registrations) was queued, or an account with no membership there that came in through the site's own single sign-on, new or not, on a site that [holds those](account-administration.md#hold-new-single-sign-on-accounts-too). No acting person (the registration's own system write); the target is the new account. With `method` `site_sso` it raises the site's `registration_pending` [alert](security-alerts.md) (the provider verified the address); a password sign-up raises nothing until the applicant confirms (`registration_confirmed`). Also written, with `requeued`, when a registration the site's [expiry](account-administration.md#when-an-applicant-turned-away-confirms-later) turned away waits again because the applicant confirmed their address (#2515): no person after the confirmation link (the system re-queued it), or the applicant when they asked on `/account`; that one raises no alert itself | `method`, `requeued` |
| `registration_approved` | Registration approved | A waiting or rejected registration was approved: by a site admin on Registrations, by the applicant accepting an invitation to the site (no person), or by a platform admin adding the address on Team. The target is the applicant | `role`, `via` |
| `registration_rejected` | Registration rejected | A site admin rejected a waiting registration, one at a time or in bulk, or the site's [expiry](account-administration.md#turn-away-unconfirmed-registrations-automatically) turned away one still unconfirmed (#2515). The person is the admin, or none for an expired row (the system rejected it); the target is the applicant, or none when the account was erased | `outcome`, `bulk`, `expired` |
| `registration_confirmed` | Registration waiting: address confirmed | Someone whose registration waits on this site confirmed their address: the moment it can be approved. One per site where they wait; not written for a row the same confirmation approved (an invitation accepted). Also written when an applicant who confirmed earlier puts a registration the expiry turned away back in the queue with **Ask to be considered again** on `/account` (#2515). The person and the target are the applicant. Raises the site's `registration_pending` [alert](security-alerts.md) | none |
| `backup_canceled` | Backup canceled | A platform admin [canceled a running backup](backups.md#cancel-a-running-backup), or [a resume of one that was waiting to start](backups.md#cancel-a-resume-that-is-waiting-to-start) (#2816), or a running [re-send to the destinations a backup missed](backups.md#re-send-a-partly-off-site-backup) (#2949). In the [instance log](#the-instance-log), never a site's. The person is the admin; the target is the backup run (target type `backup_run`) | `stamp`, `step` (the step it was on; `start` for a resume canceled before it started), `resume` (`true` only for a resume canceled before it started, absent otherwise), `resend` (`true` only for a canceled re-send, absent otherwise) |
| `backup_schedule_created` | Backup schedule created | A platform admin [created an in-app backup schedule](backups.md#schedule-backups-in-the-app) (part of #2219). In the instance log. The person is the admin; the target is the schedule (target type `backup_schedule`) | `components` (comma-joined, `db,media`), `interval`, `time_of_day` (`HH:MM`), `time_zone`, `starts_on` (ISO date), `enabled`, `keep_count`, `keep_days` ([the schedule's keep settings](backups.md#set-how-long-a-schedule-keeps-its-backups); an empty value is dropped, so a field that isn't set is absent) |
| `backup_schedule_changed` | Backup schedule changed | A platform admin changed a schedule: paused, resumed or edited it. Only when a field's value changed; resubmitting the same values records nothing. In the instance log; target as above | `changed` (the fields that changed, comma-joined), `components`, `interval`, `enabled` (the values after), `keep_count_before`, `keep_count_after`, `keep_days_before`, `keep_days_after` (absent when not set, as above). A change to the keep fields alone records `changed` as `keep_count`, `keep_days` or both |
| `backup_schedule_deleted` | Backup schedule deleted | A platform admin deleted a schedule. In the instance log; target as above | `components`, `interval`, `enabled`, `keep_count`, `keep_days` (absent when not set, as above) |
| `backup_destination_created` | Backup destination added | A platform admin [added a backup destination](backups.md#send-backups-to-several-destinations) (#2220). In the instance log. The person is the admin; the target is the destination (target type `backup_destination`). Never where it writes or a secret | `name`, `kind`, `enabled`, `prune`, `secrets_changed` (whether secret fields were given) |
| `backup_destination_changed` | Backup destination changed | A platform admin edited, enabled, disabled or moved a destination. Only when something changed. In the instance log; target as above | `changed` (the fields that changed, comma-joined, from `name`, `enabled`, `position`, `settings`, `prune` and `secrets`; never their values), `name`, `kind`, `enabled`, `prune`, `secrets_changed` |
| `backup_destination_deleted` | Backup destination deleted | A platform admin deleted a destination. In the instance log; target as above | `name`, `kind`, `enabled` |
| `backup_destination_tested` | Backup destination tested | A platform admin pressed **Test** on a destination. In the instance log. The person is the admin; target as above | `name`, `kind`, `ok`, `node` (the node the test ran on), `fingerprint` (the host key a passing test of an SFTP destination verified; absent otherwise) |
| `backup_destination_adoptions_changed` | Backup destination's adopted backup directories changed | A platform admin ticked or unticked **Let this server prune these backups** for another backup directory on a destination ([Retention on a destination](backups.md#retention-on-a-destination)). Only when something changed. In the instance log; target as above | `name`, `kind`, `adopted` and `removed` (backup-directory ids, comma-joined, or `none`) |
| `backup_destination_host_key_trusted` | Backup server host key trusted | A platform admin trusted an SFTP destination's host key, as a check showed it or as a fingerprint they typed (#2222). In the instance log; target as above | `name`, `kind`, `algorithm`, `fingerprint`, `previous_fingerprint` (`none` for the first), `how` (`scanned` or `entered`) |
| `backup_destination_host_key_mismatch` | Backup server host key changed | An SFTP destination's server presented a host key other than the trusted one, before Kiln logged in (#2222). The destination fails permanently. No person and no address. At most one per destination per hour. Raises the platform alert [`backup_host_key_changed`](security-alerts.md). In the instance log; target as above | `name`, `kind`, `offered_fingerprint`, `trusted_fingerprint` |
| `api_key_reuse_detected` | Rotated API key used again | A draft-write key that had been rotated away was presented to `POST /api/keys/rotate` more than 120 seconds after its rotation, so two parties held it, and the live key of its lineage was revoked ([self-rotation](headless-consumer-guide.md#keeping-the-key-alive-self-rotation)). No person; the target is the presented key (target type `api_key`), the IP the request's. Raises the platform's `api_key_abuse` [alert](security-alerts.md) | `name`, `revoked` |
| `ip_block_refused` | Blocked address refused | A request or socket connect from an address on the site's [block list](ip-blocking.md) was refused. **No IP address and no user agent**, and no person: nothing records a blocked address. Sampled: see below. Raises the site's `blocked_ip` [alert](security-alerts.md#blocked-addresses-raise-one-alert-per-window) unless the rule is a temporary one the scanner guard added, and is written even when the site turned that alert off | `rule`, `surface`, `source` |
| `api_key_rate_limited` | API key hit a rate limit | An API key this server verified recently (it forgets a key 2.5 to 5 minutes after the key's last successful request there) went over a rate limit an API key can reach. No person (whoever presented it is not known to be the owner); the target is the key (target type `api_key`), the IP the request's. Sampled: see below. Raises the platform's `api_key_rate_limited` [alert](security-alerts.md#api-keys-over-a-rate-limit) | `name`, `bucket` |
| `api_key_network_refused` | API key refused outside its networks | A key [bound to its own networks](api.md#api-keys-third-party-access) was presented from an address outside them, or from a socket that cannot see the client's address (#2494). The request got the `401` an unknown key gets. No person (whoever presented it is not known to be the owner); the target is the key (target type `api_key`), the IP the request's. At most one per key per alert window on each node. Raises no alert | `name`, `surface` |
| `backup_downloaded` | Backup downloaded | A platform admin [downloaded one of a backup's local files](backups.md#download-the-files-of-a-backup) (part of #2225). Recorded once every check passed and before any byte is sent, once per download request, so a link used twice in its minute records two. A file that changed or went just before the send is not sent, and its event stays. In the instance log. The person is the admin; the target is the backup run (target type `backup_run`) | `stamp`, `file` (the file's name), `kind` (`db` or `media`), `bytes`, `node` (the node that served it) |
| `backup_rescanned` | Backups rescanned | A platform admin selected [Rescan](backups.md#rescan-for-backups-missing-from-history) on the Backups page, or someone ran `bin/backup rescan` on the server (no person, `via`: `release`) (#3838). One per rescan, when it ends. A rescan that was refused, or whose server stopped in the middle, records none. In the instance log. No target | `outcome` (`ok`; `partial`: the local import, a destination or a found backup failed; `failed`: nothing found on a destination was added), `destinations`, `destinations_failed`, `imported` (from the server's own directory), `registered` (found on a destination and added), `known` (already in history), `not_recorded` (found and not added), `via` |
| `backup_hold_released` | Backup hold released | A platform admin [released a failed operation's hold on a backup](backups.md#release-a-hold) (#2228), so the backup ages like any other. A hold that ends when its operation succeeds, or when nothing claims it, records no event. In the instance log. The person is the admin; the target is the hold (target type `backup_operation_hold`). Nothing starts a hold in this release, so there are none to release yet | `stamp`, `operation` (`empty_trash` or `delete_form`) |
| `platform_alerts_changed` | Platform security alerts changed | A platform admin saved the platform's [security alert settings](security-alerts.md#turn-off-rate-limit-alerts-for-api-keys). In the [instance log](#the-instance-log), never a site's. The person is the admin; the target is the settings row (target type `platform_security_alerts`) | `disabled_kinds` |
| `sign_in_velocity_exceeded` | Failed sign-ins across many accounts | Failed password sign-ins (a wrong password, or an email address with no account) across the whole installation passed a threshold in one 15-minute window: 50 different email addresses with a failure none of them has since resolved by signing in, or 500 failures in all ([Failed sign-ins across many accounts](human-verification.md#failed-sign-ins-across-many-accounts)). No person, no address and no target; it names no account or network. At most one per window across every node, recorded whether or not the alert is on. Raises the platform alert [`sign_in_velocity`](security-alerts.md#failed-sign-ins-across-many-accounts), at most once an hour. In the instance log | `failures` (failed sign-ins in the window so far), `distinct` (addresses with an unresolved failure; present only when that threshold is the one crossed), `window_minutes`, `challenge` (`enforced`, `api_exempt` or `no_provider`: the challenge configuration in effect; `enforced` checks `/sign-in` for its network, account and address, and `POST /api/auth/sign_in` per account and client, address, and network for IPv6 clients), `installation_challenge` (`true` when browser sign-ins are now asked for the check installation-wide: a usable provider, `CHALLENGE_SIGN_IN` not `off` and `KILN_SIGN_IN_INSTANCE_CHALLENGE` not `false`; see [Installation-wide pressure](human-verification.md#installation-wide-pressure). Since 1.17; absent on older events) |
| `all_sessions_revoked_everywhere` | Everyone signed out on every site | A platform admin used [Sign everyone out on every site](account-administration.md#sign-everyone-out-on-every-site) (#2491). In the [instance log](#the-instance-log), never a site's; each site it reached gets `all_sessions_revoked_by_platform`, naming no one (#3487). Raises no security alert; every platform admin is sent a [platform notice](security-alerts.md#platform-notices). The person is the admin; the target type is `instance`, with no target id | `count`, `except_self` |
| `restore_hold_approved` | Account approved after a restore | A platform admin [approved an account held after a database restore](account-administration.md#approve-accounts-held-after-a-restore), letting it sign in again and emailing it a link to set a new password. In the [instance log](#the-instance-log), never a site's. Written with the approval whether or not the email went out. Raises no security alert. The person is the admin; the target is the account (target type `user`) | `held_since` (when the restore held the account, ISO 8601 UTC; absent when the hold's timestamp does not parse) |
| `second_factor_policy_changed` | Two-step sign-in requirement changed | A site's two-step sign-in requirement (who must hold a second factor, and the grace period) was saved, including turned off, or was turned off from the server with `KilnCMS.Release.second_factor_requirement_off/1` ([Turn the requirement off from the server](two-factor-auth.md#turn-the-requirement-off-from-the-server)). An admin's save names the admin; the server's names no person and has no IP address. The target is the setting (target type `site_second_factor_policy`). Saved at `/editor/two-factor` (#2247) | `required_for`, `grace_days`, `previous_required_for`, `change`, `via` |
| `second_factor_required` | Held for two-step sign-in setup | A sign-in was held, or refused, because the site requires a second factor of the account (#2247): sent to set one up, or a passkey-only account's password refused where its passkey cannot be used. Recorded once per sign-in, at the sign-in doors only, never for each request a held session or token makes afterwards. The person is the account | `tier`, `surface`, `reason` |
| `webhook_secret_rotated` | Webhook signing secret rotated | An admin [rotated a webhook endpoint's signing secret](webhooks.md#rotate-a-webhook-signing-secret) (#2383). The person is the admin; the target is the endpoint (target type `webhook_endpoint`). Never the secret, old or new, and never the endpoint's URL. Raises no security alert (an endpoint subscribed to `security.*` events also raises the `webhook_secret_rotated` [silencing notice](security-alerts.md#silencing-notices)) | `format` (`kiln` or `slack`) |
| `webhook_endpoint_changed` | Webhook endpoint changed | An admin added a [webhook endpoint](webhooks.md) or deleted one, gave it another URL (#3800), switched it on or off, or changed the events it is subscribed to (#4031): each decides where the site's content is sent, and which of it. One save is one event. Saving what the endpoint already has records nothing. The person is the admin; the target is the endpoint (target type `webhook_endpoint`). Never the URL, old or new, and never the secret. Raises no security alert (re-pointing, switching off or deleting an endpoint subscribed to `security.*` events, or unsubscribing it from one, also raises a [silencing notice](security-alerts.md#silencing-notices)) | `change`, `format` (`kiln` or `slack`), `added`, `removed`, `enabled`, `unpublished_events`, `form_events` (see below) |
| `role_field_grants_changed` | Role field grants changed | A custom role's [field grants](granular-rbac.md#per-custom-field-grants-and-read-restrictions) changed (#3800): on **Team**, by `mix kiln.fields.import --grants`, or by making or deleting a role that carries some. Never written when both grant maps came out as they were. The person is the admin; the target is the role (target type `role`), and the log is the role's own site's. Raises no security alert | `change`, `added`, `removed`, `write_types`, `read_types`, `widened` (see below) |
| `member_field_grants_changed` | Member field grants changed | One person's own [field grants](granular-rbac.md#per-custom-field-grants-and-read-restrictions) changed (#4031): on their membership of the site, on **Team** or by adding or removing a membership that carries some, or on their account, from code (`KilnCMS.Accounts.manage_user_access/3`; no page edits those). Never written when both grant maps came out as they were. The person is the admin, or nobody for a write from code that names none; the target is the account (target type `user`). A membership's event is in its own site's log. An account's is in the log of the site the request ran in, or the default site's when it named none. Raises no security alert | `change`, `added`, `removed`, `write_types`, `read_types`, `widened`, `level` (see below) |
| `content_exported` | Content exported | An editor or admin downloaded the content list as CSV or JSON ([Export the content list as CSV or JSON](extending-content.md#export-the-content-list-as-csv-or-json), #2377), written once when the download ends, finished or not. The person is the one who downloaded; there is no target. Never a cell value, the filter or search text, or the selected ids. Raises no security alert. The page shows a line under it (see [Find who exported private fields](#find-who-exported-private-fields)) | `type`, `format`, `rows`, `columns`, `column_count`, `include_private`, `outcome`, `selected` |
| `member_custom_role_changed` | Member custom role changed | The [custom role](granular-rbac.md#scope-a-custom-role) of a member of the site changed (#4042): assigned, replaced by another or taken away. Written for every way that happens: an edit on **Team**, a membership added or removed, an accepted invitation that names a role (by its link or through single sign-on), a write from code, and deleting the role, which records one event for each member who held it. Never written when the member's custom role came out as it was. The person is the admin, or nobody for an accepted invitation or a write from code that names none; the target is the account (target type `user`), or none when a deleted role was held by an erased account, and the log is the membership's own site's. Ids only, never the role's name. Raises no security alert | `change`, `role_id`, `previous_role_id`, `via` (see below) |
| `translations_exported` | Translation file exported | An editor or admin downloaded content for translation as [XLIFF](localization-workflows.md) (#4042), which can hold unpublished text. Written once when the file has been sent or breaks off. The person is whoever downloaded it; the target is the item (target type `content`), or none for a file of several. Never the text or the file name. Raises no security alert | `format` (`xliff`), `type` (the content types in the file, comma-joined), `rows` (how many items), `target_locale` (the language to translate into) |
| `security_log_exported` | Security log exported | An admin downloaded this log with **Download CSV** (#4042), written once when the download ends, finished or not, so a file does not hold its own entry. A download of the [instance log](#the-instance-log) is an event of the same name there, and in no site's log. The person is the admin; there is no target. Raises no security alert | `format` (`csv`), `type` (the event type it was filtered by; absent for all), `rows` (events written), `outcome` (`complete`, `disconnected`, `row_limit` or `failed`). That it was filtered by a person is not kept |
| `upgrade_requested` | Upgrade requested | A platform admin asked for the installation to be [upgraded to a version](#one-button-upgrades) ([ADR 0121](decisions/0121-a-running-kiln-only-asks-for-an-upgrade-and-an-updater-outside-it-verifies-the-signed-release-and-swaps-the-image.md)). In the [instance log](#the-instance-log), never a site's. The person is the admin; the target is the request (target type `upgrade_request`). The row itself names no one, so this event is the only record of who asked. Raises no security alert | `target_version` |
| `upgrade_request_cancelled` | Upgrade request canceled | A platform admin withdrew a pending [upgrade request](#one-button-upgrades), before the updater claimed it. In the instance log. The person is the admin; the target is the request | `target_version` |
| `upgrade_request_claimed` | Upgrade request claimed by the updater | The updater took a pending [upgrade request](#one-button-upgrades). In the instance log. No person: the updater is not an account. The target is the request. A claim repeated under the same claim id changes nothing and records nothing | `target_version`, `claim_id` (the random id the updater sent), `credential_id` (the updater's credential) |
| `upgrade_request_closed` | Upgrade request closed by a report | A terminal report from the updater ended an open [upgrade request](#one-button-upgrades), written with the report's own `upgrade_report_received`. In the instance log. No person. The target is the request | `target_version`, `outcome` (the report's), `credential_id` (the reporting credential), `was` (`pending` or `claimed`) |
| `upgrade_request_expired` | Upgrade request expired | An [upgrade request](#one-button-upgrades) ran out of time: a pending one after an hour, a claimed one two hours after its claim. Written when the sweep marks it, or when the next request takes its place, which can be later than the moment it stopped being open. Also written, at once, when the updater credential that claimed a request is revoked: the claim is given up so a new request can be made, and `reason` says so. In the instance log. No person (a release is written beside the admin's `updater_credential_revoked`). The target is the request | `target_version`, `was` (`pending` or `claimed`), `reason` (`credential_revoked` when a revocation released it; absent when its time ran out) |
| `updater_credential_minted` | Updater credential created | A platform admin created a credential for the [updater](#one-button-upgrades) ([ADR 0121](decisions/0121-a-running-kiln-only-asks-for-an-upgrade-and-an-updater-outside-it-verifies-the-signed-release-and-swaps-the-image.md)). In the [instance log](#the-instance-log). The person is the admin; the target is the credential (target type `updater_credential`). The token is in no event | `name`, `cidrs` (how many addresses or ranges it is bound to; `0` means anywhere) |
| `updater_credential_revoked` | Updater credential revoked | A platform admin revoked an updater credential. In the instance log. The person is the admin; the target is the credential. A repeat revoke records nothing | `name` |
| `updater_credential_network_refused` | Updater credential refused outside its networks | A live updater credential bound to its own networks was presented from an address outside them, or with no address Kiln could see. The request got the `401` an unknown token gets. In the instance log. No person (whoever presented it is not known to be the updater); the target is the credential, the IP the request's. At most one per credential per alert window on each server. Raises no alert | `name` |
| `provenance_key_rotated` | Provenance signing key rotated | The ML-DSA-65 key Kiln generated for signing published content was [replaced with a new one](provenance.md#rotate-the-generated-ml-dsa-65-key) (#3829), from the **Content signing** page or from a shell on the server. In the [instance log](#the-instance-log). The person is the platform admin, or none from a shell. The target is the new key's row (target type `provenance_signing_key`). Raises no security alert | `old_key_id`, `new_key_id` (key ids, which are public), `via` (`release` from a shell on the server; absent otherwise) |
| `provenance_key_forgotten` | Retired provenance signing key deleted | A retired ML-DSA-65 key that no configured `SECRET_KEY_BASE` opens was [deleted](provenance.md#forget-a-retired-key) (#3829), in the same two ways. In the instance log. The person is the platform admin, or none from a shell. The target is the deleted key's row (target type `provenance_signing_key`). Raises no security alert | `key_id`, `via` (as above) |
| `provenance_key_trusted` | Stored provenance signing key accepted | An operator had Kiln accept the [stored RSA signing key it was refusing](provenance.md#if-kiln-refuses-the-stored-rsa-key), from a shell on the server. In the instance log. No person. The target is the key's row (target type `provenance_settings`), or of the mail settings (`mail_settings`) when it was the [mail signing key](direct-email-delivery.md#if-kiln-refuses-the-mail-key). Raises no security alert | `key_id`, `via` (always `release`) |
| `upgrade_report_received` | Upgrade report received | The updater reported what it did or refused ([one-button upgrades](#one-button-upgrades)). In the instance log. No person. The target is the report (target type `upgrade_report`). A report is stored and recorded whether or not the request it names is still open. Raises no security alert | `outcome` (`upgraded`, `refused`, `failed`, `rolled_back`, or `unknown` for one this release has no name for), `reason`, `from_version`, `to_version`, `trigger` (`button`, `automatic`, or `unknown` for one this release has no name for), `request_id`, `credential_id`, `closed_request` (whether it closed the request it names) |
| `form_entries_exported` | Form entries exported | An admin downloaded a form's entries with **Export CSV** on its **Entries** tab (#3816), written once when the download ends, finished or not. The person is the admin; the target is the form (target type `form`). Never an entry's data. Raises no security alert | `form_id`, `form_slug`, `rows` (entries sent), `outcome` (`complete`, or `disconnected` when the browser went away), `state` (the status it was filtered by: `new`, `reviewed` or `spam`; absent for all) |
| `form_file_downloaded` | Form entry file downloaded | An admin downloaded a file attached to a form entry (part of #2263), one event per download. The person is the admin; the target is the file's row (target type `form_file`). Never the file's name, which can be a person's, and never the entry's data. Raises no security alert | `form_id`, `entry_id`, `file_id` |
| `governance_exported` | Governance trail exported | An admin downloaded a content item's [governance trail](governance-dashboard.md) as JSON or CSV, or the site's [content health](content-lifecycles.md) list as CSV (#3816). The person is the admin; the target of a trail is the item (target type `content`), and the health list has none (its row reads **Content health list exported**). Never what the file said. Raises no security alert | `kind` (`trail` or `health`), `format` (`csv` or `json`), `type` (the item's content type, for a trail), `rows` (items listed, for the health list) |
| `form_entries_deleted` | Form entries deleted | Form entries were deleted in bulk (#2265). `reason` `retention`: the daily retention prune deleted a form's entries that were past its retention, one event per form that lost any, with no person (an admin who runs the prune by hand is named); the target is the form (target type `form`). `reason` `erasure`: an admin erased a visitor's entries by email address from **Forms → Form settings**, one event per request even when nothing matched; the person is the admin, with no target. Never the address asked for and never an entry's data. Raises no security alert | `deleted` (how many entries), `reason` (`retention` or `erasure`), `form_id` and `form_slug` (retention only) |
| `form_entry_held_wrong_host` | Form entry held: verified on another host | A form's first entry was held in Spam because its human-verification check was completed on a host the form doesn't accept: one this deployment does not serve or, with the [site's own keys](human-verification.md#which-hostnames-count), one the site does not (#2503; see [Review held submissions](human-verification.md#review-held-submissions)). Once per form: later holds on the form record nothing while this event is in the log, and once retention deletes it the next hold records a new one. No person, no IP address, no user agent; the target is the form (target type `form`). Never the entry's values and never the host the provider reported, which anyone can choose by solving a check on a site of their own. Raises the site alert [`form_held_wrong_host`](security-alerts.md#what-raises-an-alert) | `form_id`, `form_slug` |
| `form_check_unusable` | Human-verification settings can't be used | A form entry was held in Spam, or a submission with a file refused, because the [site's own human-verification settings](human-verification.md#when-the-settings-cannot-be-used) can't be used (#4017). Also recorded by a submission to a form that is closed because it requires a file while the site's provider is no longer available. Once per site since those settings were last saved with a change, whichever form or reason comes next; once retention deletes the event, the next such submission records a new one. No person, no IP address, no user agent; the target is the form it was noticed on (target type `form`), but every form on the site that asks for a check is affected. Never a key, the provider's answer or anything from the submission. Raises the site alert [`form_check_unusable`](security-alerts.md#what-raises-an-alert) | `reason` (`secret_unreadable`: the saved secret key can't be decrypted; `secret_refused`: the provider refuses it; `provider_gone`: the provider is no longer available), `form_id`, `form_slug` |

`method` is `password`, `password_reset`, `magic_link`, `sso`, `passkey`,
`second_factor` or `other`. `reason` is `invalid_credentials`,
`invalid_code`, `challenge_failed` (the human-verification provider refused
the token), `challenge_unavailable` (the provider could not be reached and
the attempt was refused anyway, or [the server could not run the
check](human-verification.md#when-this-server-cannot-run-the-check)) or
`breached_password` (the right password,
refused at sign-in because it is in a known breach, #2407). A sign-in that was merely asked for a check,
with no token, records nothing: it is not a failed attempt. `scope` is `account`, `address`, `second_factor` or
`settings`. `change` is `created`, `updated` or `removed`; `provider` is
`site_oidc` or `site_sso_domain`. `setting` is the settings resource's short
name, for example `site_mail_relay`; it names the setting and never its value.

`second_factor` (#2826) records which second factor the second-factor prompt
dealt with: `totp`, `passkey` or `recovery`. On `sign_in` it is the factor the
sign-in actually passed, taken from the verified account, so it is exact (and
`sso` when the operator's provider's second step stood in for the prompt,
[ADR 0125](decisions/0125-the-operators-single-sign-on-provider-may-stand-in-for-kilns-second-step-off-by-default-and-never-for-the-recent-second-step-actions.md)):
`recovery` is a spent recovery code (which also writes `recovery_code_used`),
`totp` an authenticator code, `passkey` a passkey step-up. On `sign_in_failed`
it names the channel the refused step came through, not the factor the person
meant to use: the code form is one field, so a wrong recovery code is recorded
as `totp` — it cannot be told apart from a wrong authenticator code at the
prompt — and only a refused passkey step-up is `passkey`. The key is absent on
a one-factor sign-in, and on any `sign_in_failed` that was not at the
second-factor prompt (a wrong password, a human-verification refusal, a
breached password). The page shows it as a sub-line under the event
("Authenticator app", "Passkey" or "Recovery code"), and the CSV carries it
in the `metadata` column.

On `content_exported` (#2377): `type` is the export's content type
identifier, or `all` for all types; `format` is `csv` or `json`; `rows` is
the number of rows sent to the browser; `columns` is the field column names,
comma-joined, as many whole names as fit the 200-character cap (a name is never
cut), and `column_count` the full number, so a cut list shows. With no field
columns, `columns` is absent and `column_count` is `0`. `include_private` is
`true` when a private field was among the columns written (asking with
`private=1` alone is not enough). `outcome` is
`complete`, `disconnected` (the browser went away before the end),
`time_limit`, `row_limit` (the [export limits](extending-content.md#export-the-content-list-as-csv-or-json)
stopped it part-way) or `failed` (anything else raised). `selected` is the
number of distinct ids an **Export selected** download named, and is absent
for a filtered one; the page shows it as "selection of N".

The role events carry what the [security alerts](security-alerts.md) need to
tell a new site admin from a new platform admin (#2245):

- `level` (on `role_granted`, `role_revoked` and `elevation_granted`) is
  `site` for a membership and `platform` for the account's own role.
- `change` (on `role_revoked`) is `removed` (the membership was deleted),
  `demoted` (the role was lowered) or `grant_revoked` (a temporary role ended
  early). For `removed`, `role` is the role the member effectively held, so
  removing a member whose admin power came from a live temporary grant
  records `admin`.
- `via` (on `role_granted` and `elevation_granted`) is `legacy_carry` when an
  account from before multi-site memberships got its first membership and its
  standing role or grant was copied onto it. It held that role already.
  Absent otherwise.

`audiences_changed` (#3395) records a member's audiences before and after.
`added` and `removed` are what the write put in and took out, and `audiences`
and `previous_audiences` the whole set after and before, each as sorted,
comma-joined audience names (`member,public`); an empty set is left out. A
list longer than the 200-character cap keeps as many whole names as fit and
ends in how many were left out (`gold,member,…+3`).
`via` says which write it was:

- `console`: an admin's save on the audiences panel (`OrgMembership`
  `:change_audiences`), including the first membership it gives an account
  that had none.
- `edit`: any other membership edit that changed the audiences
  (`OrgMembership` `:update`).
- `create`: a new membership created with audiences.
- `billing`: the [paid-membership](memberships.md) recompute, after a
  membership started, lapsed or was comped. No person.
- `legacy_carry`: an account from before multi-site memberships got its first
  membership, and its account-wide audiences were copied onto it. It held them
  already. When an admin's save on the audiences panel gives such an account
  its first membership, the audiences are the ones the admin chose, so the
  event says `console`; the role event of the same write still says
  `legacy_carry`.

An approved registration records none: the row was queued with no audiences
and approval keeps them, so nothing changed. The account-wide audiences
column (`User` `:manage_access`) is a legacy record no access check reads, and
its changes are not recorded.

`role_field_grants_changed` (#3800) records how much a role's field grants
changed, never which fields: open the role on **Team** to see what it grants
now.

- `change`: `created`, `updated` or `deleted`, what was done to the role.
- `added` / `removed`: how many grant entries were put in and taken out, write
  and read grants together.
- `write_types` / `read_types`: how many content types' write grant
  (`field_grants`) or read grant (`field_read_grants`) changed.
- `widened`: `true` when the role allows something it did not before: a type's
  grant was removed (a type without one is not restricted), or a list gained a
  field it did not cover. So deleting a role that carries grants is `true`, and
  creating one is `false`. It judges the role alone, so `false` does not say
  that nobody gained anything: a member's own grants and their account's decide
  too, and a role's grant for a type takes the place of a narrower one on the
  account
  ([granular-rbac.md](granular-rbac.md#per-custom-field-grants-and-read-restrictions)).

`member_field_grants_changed` (#4031) counts the same way for one person's own
grants. Open the member on **Team** to see what they hold now.

- `level`: `site` for the grants on a membership, `platform` for those on the
  account, which apply on every site where neither the membership nor its
  custom role has an entry for the type.
- `change`: `created`, `updated` or `deleted`, what was done to the membership.
  Always `updated` for an account.
- `added`, `removed`, `write_types`, `read_types`: as above.
- `widened`: `true` when the grants allow something they did not before. For
  each content type, the first of the membership, its custom role and the
  account to have an entry decides, so for a membership the three are compared
  together: giving a member an entry of their own is `true` when it is wider
  than the role's entry it takes the place of, and taking it away again is
  `false`. A custom role assigned in the same save does not count: it is
  an event of its own, `member_custom_role_changed`. For an account,
  only the account's own grants are compared. Absent when a membership was
  removed.

`member_custom_role_changed` (#4042) says which custom role, by id:

- `change`: `assigned` (the member had none), `changed` (another one) or
  `removed` (none now).
- `role_id` / `previous_role_id`: the custom role held after and before. Each is
  absent when there was none. A role's own `role_field_grants_changed` events
  carry the same id as their target.
- `via`: `membership_removed` when the membership itself was removed, or
  `role_deleted` when the custom role was. Absent for every other write. An
  accepted invitation has its own `invitation_accepted` event beside this one.

It does not say whether the member may now do more or less: that depends on the
role's type scopes and field grants, the member's own and the account's.

`webhook_endpoint_changed` (#3800, #4031) says what about the endpoint changed:

- `change`: `created`, `repointed` (another URL, whatever else changed with
  it), `updated` (the same URL, switched on or off or with other events) or
  `removed`.
- `added` / `removed`: how many events it was subscribed to and unsubscribed
  from. Absent when an update left the events alone. Counts only: open the
  endpoint on **Webhooks** to see its events.
- `enabled`: whether an update switched it on (`true`) or off (`false`). Absent
  when it did neither.
- `unpublished_events`: the events carrying [unpublished
  content](webhooks.md#event-names--payload) (`created`, `in_review`, `returned_to_draft`) that the
  endpoint's URL receives now and did not before, such as
  `page.created,page.in_review`. An endpoint that is off receives none, so
  switching one on, or giving it another URL, names the ones it already had. A
  long list ends in a count of the names left out (`…+3`). Absent when there
  are none.
- `form_events` (#4042): `form.submitted`, which sends what visitors typed into
  a form, when the endpoint's URL receives it now and did not before, on the
  same terms. A new endpoint is subscribed to it by default. Absent otherwise.

Replacing a member's live temporary **admin** grant with a lower temporary
role records two events: the `elevation_granted` of the new grant, and a
`role_revoked` (`role` `admin`, `change` `grant_revoked`) for the admin power
it ended.

A seat that `mix kiln.beta.round` creates (`KilnCMS.Beta`) is a new account
whose tier is then raised through `User` `:manage_access`, so it records one
`role_granted` in the default site's log: `level` `platform`, no person (the
task runs with no signed-in user), and `previous_role` `viewer`, because a new
account starts at the default viewer and is raised from there in the same
transaction. An admin seat (the facilitator of an authoring round, every
tester of an operator round) also raises the platform `new_admin`
[alert](security-alerts.md); an editor seat raises none, as a platform role
raised short of admin never does. An address that already has an account is
adopted, and records a `role_granted` or `role_revoked` from the role it held,
or nothing if it already held the seat's tier. For an editor seat, an adopted
account that belongs to a site has its default-site membership moved to the
seat's tier too, recorded the same way with `level` `site`. Before #2641 a new seat was
written straight to the database and recorded nothing.

For `api_key_created`, `via` is `rotate` when the key was minted by rotating
its predecessor (absent for a key an admin minted), and `live_writes` is
`true` when the key was minted with [Live writes](mcp.md#live-writes)
(`false` otherwise; absent on a rotation, which only draft-write keys do).
`cidrs` is how many networks the key is bound to (`0` for a key that works
from anywhere), never the networks themselves. For
`api_key_reuse_detected`, `name` is the presented key's name and `revoked` the
number of live keys of its lineage the detection revoked; a lineage that is
already dead records nothing.

For `ip_block_refused`, `rule` is the block rule that matched, as stored in
canonical form (`203.0.113.7/32`, `2001:db8:1:2::/64`), and `surface` is
where the refusal happened: `http` (a request), `live` (a page's LiveView
connection), `gql` (`/ws/gql`), `collab` (`/ws/collab`) or `bridge`
(`/ws/bridge`). An alert masks the rule like an address
([IP addresses in alerts](security-alerts.md#ip-addresses-in-alerts)); the log
keeps it whole. `source` is `scanner_guard` when the rule that matched is a
temporary one the [scanner guard](ip-blocking.md#block-scanners-automatically)
added, and such an event raises no alert. It is absent for an admin's rule
(the event, and the webhook payload built from it, have only `rule` and
`surface`), and for a rule created before the column recording who added it
existed. For `api_key_rate_limited`, `name` is the key's name and
`bucket` the rate limit it went over: `api`, `gql`, `media_upload`,
`media_transform`, `plugin_endpoint`, or since #2809 `media_render`,
`preview_api`, `unlock` or `feed_join`. For `api_key_network_refused`, `name`
is the key's name and `surface` where it was refused: `api` (JSON:API,
GraphQL, `/mcp`, the change feed or the API docs), `rotate`
(`POST /api/keys/rotate`) or `bridge` (`/ws/bridge`). For `platform_alerts_changed`,
`disabled_kinds` is the platform alert kinds off after the save,
comma-separated, or `none`.

For `session_idle_expired`, `timeout_minutes` is the timeout that applied,
`tier` is `admin` when it was the administrators' own timeout and `member` when
it was everyone's, and `surface` is where it was noticed: `http` (a request),
`live` (an open page), `remember_me` (a remember-me cookie that sat unused too
long) or `collab` (a collaborative-editing connection, at its connect or its
30-second re-check, which can notice an idle session with no page of it left
open). A `collab` event carries no IP address or user agent. For `all_sessions_revoked`, `count` is the number of browser sessions
signed out (remember-me cookies and two-factor holds are not counted) and
`except_self` is `true` when the admin kept their own browser. Saving the idle
timeout itself is `org_setting_changed` with `setting` `site_session_policy`.
For `socket_session_ended`, `surface` names which socket re-check closed it:
`gql` today, for a `/ws/gql` subscription socket.
For `all_sessions_revoked_everywhere`, `count` is the number of browser
sessions and headless app tokens signed out on every site (remember-me cookies
and two-factor holds are not counted) and `except_self` is `true` when the
platform admin kept their own browser. For `all_sessions_revoked_by_platform`,
`count` is that site's share of the same: its browser sessions and headless
app tokens signed out. Sessions bound to no site are in the instance event's
`count` and in no site's, so the sites' counts can add up to less.

For `admin_access_refused`, `surface` is where the refusal happened: `http`
(a console, `/setup` or sign-in page), `api` (`POST /api/auth/sign_in` or
`/api/auth/sign_in/verify`), `live` (a page's LiveView connection) or `collab`
(the collaborative-editing socket). A refusal because the list could not be read
is not an event; it is only counted (see
[admin-allowlist.md](admin-allowlist.md#when-the-list-cannot-be-read)).

For `admin_allowlist_changed`, `state` is `on` or `off` after the save,
`pending` for a save that narrows the list and waits for confirmation (#2494;
`count`, `added`, `removed` and `sign_in` then describe the waiting list),
`discarded` for an admin dropping a waiting list, or `lapsed` for a waiting
list nobody confirmed within 10 minutes (#3941). For the last two the counts
describe the list dropped, and a lapse has no person and no IP address. `count` is the number of entries after it, `added` and `removed` how many entries the
save added and removed, and `sign_in` whether the list also gates sign-in
after it (`restricted` or `open`, "Also restrict sign-in", #2493; absent on
events from before that setting). The entries themselves are never recorded: an allowlist
is often the admins' own home and office addresses, and the log keeps what it
records for its whole retention. The page shows the current entries. This
event replaces `org_setting_changed` for this setting, so a save is still
exactly one event. `admin_allowlist_confirmed` carries the same keys, with
`state` `on`, `added` and `removed` counted against the list it replaced. A
waiting list that lapses is recorded once, when the sweep finds it (every 5
minutes, `KILN_ADMIN_ALLOWLIST_LAPSE_CRON`) or when a save, a discard or the
server override clears it first, so the event's time is a little after the
lapse. For `admin_allowlist_overridden`, `change` is `cleared` or
`added` and `count` the number of entries after the change.

For `second_factor_policy_changed`, `required_for` is who the requirement
covers after the write (`off`, `admins`, `editors` for editors and
administrators, or `everyone`), `grace_days` the grace period after it (0 to
90), and `previous_required_for` who it covered before (`off` when the site had
never saved one). `change` is `weakened` when the write covers fewer roles or
gives a longer grace, else `strengthened` when it covers more roles or gives a
shorter one, else `unchanged`; a write that does both, say covering one more
role but doubling the grace, is `weakened`. `via` is `admin` for an admin's
save and `console` for `KilnCMS.Release.second_factor_requirement_off/1`. This
event replaces `org_setting_changed` for this setting, so a write is still
exactly one event.

For `security_log_retention_changed`, `days` and `previous_days` are the
window as stored after and before the write (365, the default, when the site
had no saved window, and after a reset). `effective_days` and
`previous_effective_days` are the windows in force once the server's minimum
applied ([Minimum retention](#minimum-retention)); `0` is forever in all
four. `change` compares the windows in force: `lowered` when events are now
kept for less time (365 to 90, `0` to 400, a reset from 400 to the default),
`raised` when for longer, else `unchanged`. A stored value below the minimum
counts as the minimum, so saving 120 over a stored 30 with a minimum of 90 is
`raised`. `via` is `admin` for a person's save and `server` for a write with
no actor. This event replaces `org_setting_changed` for this setting, so a
write is still exactly one event.

For `second_factor_required` (#2247), `tier` is the account's role on the
site, `surface` the sign-in door (`browser` or `api`), and `reason` is
`not_enrolled` (no second factor: sent to set one up, or at
`POST /api/auth/sign_in` refused with a `403`), `passkey_host` (a passkey-only
account's password refused on a site's own host, where its passkey cannot be
used) or `headless_passkey` (the same account at `POST /api/auth/sign_in`).
A refused API request with a held account's token records no event; it emits
telemetry instead ([Observability](observability.md#refused-api-credentials)).

`proof` says how an enrollment was vouched for
([When the emailed code is asked for](two-factor-auth.md#when-the-emailed-code-is-asked-for)):
`email` (the session confirmed a code mailed to the account),
`email_skipped_no_relay` (the code was owed but the site has no working mail
relay), `magic_link_session` (the session signed in by magic link, password
reset or account confirmation, which proved the mailbox) or `not_required`
(no site holds the account, or the session signed in with single sign-on or a
passkey, or with a password before the deadline). It is absent on an
enrollment made without a web session's context.

For `sign_in_unlock_requested`, `surface` is `browser` for a link asked for
on `/sign-in/unlock` and `api` for one asked for through
`POST /api/auth/recovery` (#2511). For `sign_in_unlocked`, `was_locked`
is `true` when the account was still paused at the moment of the redeem and
`false` when the pause had already ended on its own. For
`sign_in_unlock_refused`, `reason` is `invalid` (made up, malformed, or not an
unlock link), `expired` (older than 15 minutes), `used` (already redeemed, or
revoked by a password change or reset), `wrong_site` (opened on another site's
host; the link is not spent and still works on its own site) or
`account_changed` (the account's address changed, or the account was erased;
also every link mailed before a `SECRET_KEY_BASE` rotation, whose address check
was keyed from the old value, [secrets-rotation.md](secrets-rotation.md#what-breaks))
or `unavailable` (#2511: the link was good, but the sign-in counters could
not be cleared; the link is not spent, and the person is asked to try again).
The person sees one page for all of them but `unavailable`. Opening a link
without pressing the button records nothing. For `sign_in_pause_lifted`,
`was_locked` is `true` when the account was paused at the moment of the lift
and `false` when it was not (the counter is cleared either way).

For `registration_queued`, `method` is `password` (a sign-up at `/register`)
or `site_sso` (an account the site's own single sign-on brought in, newly
created or not; the event carries the address the sign-in came from).
`member_registered` has the same `method`, for a site where nobody waits. `requeued` is `true` when a
registration the site's
[expiry](account-administration.md#when-an-applicant-turned-away-confirms-later)
turned away waits again (#2515), and absent otherwise; such an event has no
`method`, so it raises no `registration_pending` alert of its own (the
confirmation's, or the button's, `registration_confirmed` does). Its person
is none (the system, after the confirmation link) or the applicant (who
asked on `/account`). For `registration_approved`,
`role` is the tier the membership now grants and `via` says how:

- `queue`: a site admin approved it on the Registrations page, always as
  `viewer`. The person is that admin;
- `invitation`: the applicant accepted an invitation to the site, which
  approves the registration with the invited tier
  ([Invitations and registrations](account-administration.md#invitations-and-registrations)).
  No person: the system honors the invitation (`SystemActor` `:invitations`);
- `added`: a platform admin entered the address in Team's **Add or invite**,
  approving it with the tier they picked. The person is that admin. This is
  also how a rejection is overridden from Team, so a `registration_approved`
  with `via` `added` after a `registration_rejected` for the same target is
  that override.

`via` is read from the invitation the approval names, never taken from the
caller (#2515): an approval by invitation must name an invitation to the
same applicant, site and tier, and only a platform admin's direct add names
none.

For `registration_rejected`, `outcome` is `kept` (the account and its row
stay) or `erased` (#2514: the site erases unconfirmed applicants it rejects,
and this account qualified, so it was
[erased](account-administration.md#erase-unconfirmed-applicants-you-reject) in
the same transaction; the row stays, `:rejected`). `bulk` is `true` on each
row of a [bulk rejection](account-administration.md#reject-many-registrations-at-once)
(#2515), and absent on one rejected on its own. `expired` is `true` on a
row the site's
[expiry](account-administration.md#turn-away-unconfirmed-registrations-automatically)
turned away (#2515), and absent otherwise; such an event has no person (the
system rejected it), always has `outcome` `kept` (the expiry never erases)
and names the applicant as its target. An `erased` event has **no
target**: it is recorded after the erasure, and a target would only point at
an account that no longer identifies anyone. The person is still the admin who
rejected, not the system actor that ran the erasure. Neither the queued row
nor any approval writes a `role_granted` as well. Changing any of the
Registrations settings (closing registration, either approval switch, or what
rejecting does to the account) is `org_setting_changed` with `setting`
`site_registration`. A refusal by a closed site has no event of its own;
its single sign-on refusals are in the server log.

For `ip_auto_blocked`, `reason` is `miss_threshold` or `bait_path`, `count` is
the threshold that was crossed, and `window_minutes` and `block_minutes` are the
settings in force. `fetch_metadata` is `true` when the request that tripped the
block carried browser Fetch Metadata (`Sec-Fetch-Mode` or `Sec-Fetch-Dest`, or
a `Sec-Fetch-Site` other than `none` or `same-origin`), and absent otherwise.
It is what the client sent, not proof of a browser: a run of such blocks for
different addresses suggests a page elsewhere is sending visitors' browsers to
missing paths (see
[How a visitor can end up blocked](ip-blocking.md#how-a-visitor-can-end-up-blocked)).
The requested path is attacker-controlled and is never
recorded. The rule the guard stores is created by a system actor, and
`org_setting_changed` is only written for a person's change, so an automatic
block produces `ip_auto_blocked` alone.

`resent` is `true` for a resend, and for inviting an address whose invitation
had expired. The two invitation events target the invitation (target type
`invitation`), never the invited address, which is not stored in the log. When
the invitee accepts, the membership that creates is recorded as `role_granted`
with no person, because nobody signed in did it; the target is the new or
existing account. An invitee who was already a member at a lower tier is
raised to the invited one (`OrgMembership` `:raise_role_by_invitation`,
#2452), also recorded as `role_granted` with no person, with `role` and
`previous_role`; one who already held the invited tier or a higher one is left
as they were, and no role event is recorded. Every accept, whatever it changed,
also records `invitation_accepted` (#2575), with the invitee as the person, the
invitation as the target, `outcome` (`joined`, `raised` or `already_member`),
`role` (the tier they now hold) and `via` (`link` for the mailed link, `sso`
when a single sign-on for an address with no account honoured it, #2450), so
an accept that changed nothing still shows in the log. When that invitation
named a custom role the member doesn't have, the event also has `custom_role`
`not_applied` (#3180): the role was not given, and the event doesn't say which
it was. The key is absent otherwise. When an admin changes a member's tier
or custom role, or removes them, the invitation still pending for that
person's address on that site is retired (`Invitation` `:retire`, #2452) and
recorded as `invitation_revoked`, with that admin as the person and the
invitation's tier as `role`, beside the `role_granted` or `role_revoked` of
the change itself. Removing a member's last membership can leave a rejected
registration on the site
([Remove someone and keep them out](account-administration.md#remove-someone-and-keep-them-out));
only the `role_revoked` is recorded, no `registration_rejected`, since nobody
decided a registration. Adding the address directly with **Add or invite** retires
its pending invitation the same way, recorded as `invitation_revoked` with the
admin who added it as the person (#2575).
When the invitee had a waiting or rejected registration on
the site, accepting approves that row instead, recorded as
`registration_approved` with `via` `invitation` and no `role_granted`.

When the invitee sets a password over an account someone registered for the
address but never confirmed, accepting takes that account over and removes
every credential the first registrant could have set up (#2453). Each removal
is recorded with no person, beside the membership's own event: `second_factor_removed`
(`kind` `totp`, `via` `invitation`) when the account had confirmed two-step
verification, `passkey_removed` (`name`, `via` `invitation`) for each passkey,
targeting the account, and `api_key_revoked` (`name`) for each key that was
still live, targeting the key. They go to the log of the site the invitation
page was opened on, or the invited site when the request names none. A
confirmed account accepting with one click loses nothing and records none of
these. `via` is absent on the events a person causes.

A password reset finished on an unconfirmed account, and a magic-link sign-in
to one, take it over the same way (#2594) and record the same events, with
`via` `password_reset` or `magic_link`, in the log of the site the request
came from (the default site when it names none). A reset or a magic link on a
confirmed account removes nothing and records none of these.

### One-button upgrades

A platform admin can ask for the installation to be upgraded, and a program
outside the app, the updater, does the work and reports back ([ADR 0121](decisions/0121-a-running-kiln-only-asks-for-an-upgrade-and-an-updater-outside-it-verifies-the-signed-release-and-swaps-the-image.md)). The request, the report,
the updater's actor, its credential and the three
[endpoints it calls](api.md#updater-endpoints) exist; the button, the page
that creates a credential and the updater itself do not yet, so nothing
writes these events on a deployed site until they do.

Six events cover the request and the report, all in the
[instance log](#the-instance-log):

- `upgrade_requested` and `upgrade_request_cancelled` name the platform
  admin who asked or withdrew. The request's own row names no one, so these
  events are the only record of who it was, and erasing that account clears
  the name from them like any other event.
- `upgrade_request_claimed`, `upgrade_request_closed`,
  `upgrade_request_expired` and `upgrade_report_received` have no person.
  The first, second and fourth carry `credential_id`, the id of the
  updater's credential, so a forged report can be traced to the credential
  that sent it.

Nothing is recorded when the updater polls for an open request, when a page
reads one, or when a claim is repeated under the same claim id. A report
carries no free text and no log lines, so neither does its event.

Three more cover the credential the updater presents, also in the instance
log:

- `updater_credential_minted` and `updater_credential_revoked` name the
  platform admin who created or revoked it. A second revoke of the same
  credential records nothing. A first revoke also ends the open
  request that credential claimed, if it claimed one, and that is recorded
  as `upgrade_request_expired` with `reason` `credential_revoked`, in the
  same transaction, so the two events are written together or not at all.
- `updater_credential_network_refused` has no person. It is written when a
  credential that is still live, and bound to its own networks, is presented
  from outside them: someone holds the token who is not where the updater
  runs. It is noted at most once per credential per alert window on each
  server, and raises no alert.

Nothing is recorded when a credential authenticates: the updater polls, and
an event per poll would bury the log. The credential's last use is kept on
its own row instead, to the minute. Nothing is recorded either for a token
that is unknown, malformed, revoked or expired: anyone on the internet can
send one, so an event for each would let a stranger fill the log, as with
an unknown API key.

### Provenance signing keys

`provenance_key_rotated`, `provenance_key_forgotten` and `provenance_key_trusted` are in the
[instance log](#the-instance-log), because the keys sign for every site
([provenance.md](provenance.md#key-rotation)).

- Each is written in the same transaction as the change. If the event can't be
  written, the key is not rotated, deleted or accepted.
- From a shell on the server there is no person to name, so the event has none
  and shows `Via: the server`. Find out who was on the server another way.
- A key id is the fingerprint of a public key and no secret. On a row that was
  changed outside Kiln it can be any text: the event then holds that text, cut to
  200 characters, or leaves it out when it is blank.
- A refused rotation, deletion or acceptance records nothing. Nor does the first key Kiln
  makes, or a key id added to `KILN_PROVENANCE_REVOKED_KEY_IDS`: that is a change
  of the deployment's environment.

### API key live writes

Tags, categories, tag groups and payload links have no draft and no version
history: a write to one is public the moment it commits. So every such write
made with an API key records `api_key_live_write`, in the same transaction as
the write. If the event cannot be written, the write is rolled back.

- **Which writes.** A tag, category or tag group created or changed
  (`:create`, `:update`), and a content link created, changed or deleted
  (`:create_link`, `:update_link`, `:destroy_link`). With any key, on any
  surface, whether or not the key has [Live writes](mcp.md#live-writes).
  A person's own write (the console, a signed-in session) records nothing.
- **Who and what.** The person is the key's owner. The target is the record:
  target type `tag`, `category`, `tag_group` or `content_link`, and its id.
  The event goes to the log of the site the write was made on. It carries
  the request's IP address and user agent when the write came over `/mcp`,
  and none when it came over JSON:API or GraphQL.
- **`metadata`.** At most eight keys on one event:
  - `key_id` and `key_name`: the key the write came through.
  - `surface`: `mcp` for an `/mcp` tool call, `api` for anything else
    (JSON:API or GraphQL).
  - `action`: `created`, `updated` or `deleted`.
  - A tag, category or tag group: `to_name` and `to_slug`, the values
    written. On an update, `from_name` and `from_slug` are the values before,
    and are present only when that value changed.
  - A content link: `source_state`, the state of the link's source record
    (`draft`, `in_review`, `published`, `archived`), or `scheduled` for an
    unpublished source with a publish date; and `to_label` (the label
    written) and `from_label` (the label before, on an update that changed
    it, or the label removed, on a delete).

Values are cut at the usual 200 characters. A category's description, a
link's `metadata` and the rest of a long label are not kept, so the event says
who changed what through which key; it is not a copy to restore from. Like
every event, it is pruned with the log's
[retention](#set-how-long-events-are-kept).

### Failed sign-ins, refusals and rate-limited keys are sampled, lockouts are not

A password-guessing flood must not fill the log, so at most **5 failed
sign-ins per IP address per 15 minutes** are written; the rest are dropped.
Anyone outside an admin allowlist can cause `admin_access_refused` just by
opening `/sign-in`, so it is capped the same way, at **5 per address per 15
minutes** on each site, with its own counter (a flood of one cannot use up the
other's budget). Anyone can post made-up unlock links, so
`sign_in_unlock_refused` is capped the same way again, at **5 per address per
15 minutes** on each site, with a counter of its own. Anyone can open a
`/ws/gql` subscription with a dead bearer and make the re-check close it, so
`socket_session_ended` is capped the same way too, at **5 per address per 15
minutes** on each site, with a counter of its own. An IPv6 address counts as
its `/64`, because one client can rotate through its whole prefix.
Anyone on a site's block list can cause `ip_block_refused` with every
request, so it is thinned out twice. First in memory, on each server, with no
database write: the first refusal of each client network (an IPv4 address, an
IPv6 `/64`) per site per 15-minute window passes, and at most 20 networks per
site per window, counted separately for admins' rules and the scanner guard's
(so up to 20 of each). Then it is capped at **1 per client network per site per 15
minutes** across servers. The network is the sampling key only: it is hashed
in the counter table and never stored as text. `api_key_rate_limited` is
noted once per key and limit per window on each server, in memory, and
capped at **1 per key and limit per 15 minutes** across servers.
`api_key_network_refused` is noted once per key per window on each server and
capped at **1 per key per 15 minutes** across servers.
Each lockout is written once per subject and scope per 15 minutes (a locked
account refuses every attempt until its window rolls, and one event says so).
When a site has the `failed_sign_ins` [alert](security-alerts.md#failed-sign-ins-are-counted-per-site)
turned on, every failed sign-in is also counted on the site's alert tally
before sampling, and the one attempt that brings the site to 10 in a window is
written even when its address has used up its 5. A sign-in refused for a
breached password (reason `breached_password`) is neither sampled nor counted
on the alert tally: only the right password gets that far, so it is not a
guess, and a flood cannot produce it. Both counters live in the same database-backed store as the sign-in throttles
(`KilnCMS.Accounts.ThrottleStore`), so they hold across nodes and restarts.

### Which site's log

An event is written to the log of the site the request resolved to. A request
to an unknown host has no site and records nothing. A failed sign-in or lockout
labels the account only if it belongs to that site (a membership on it, or the
legacy no-membership account on the default site); an account of another site
appears as an unknown address. The exception is a sign-in refused for a
breached password (#2407): it goes to the log of each site whose policy
refused it, whichever host the person signed in on, and nothing is written
to the request's site unless it is one of them. If those sites can't be read
(only a platform admin's are read at that point, and the read can fail), the
event is written once to the request's site instead (#3438), so the refusal
is never lost; it names no other site, and the account is labelled only if
it is a member there. A role change is written to the log of the
membership's own site, whichever site the admin was viewing; a user's global
role is written to the site the request ran on (`mix kiln.beta.round` and
`priv/repo/seeds.exs`, which have no request, write their role changes to the
default site's).
Invitation events likewise go to
the invited site's log. Registration events go to the log of the site the registration
is for, whichever host the deciding admin was on. A canceled backup belongs to the
whole installation, not to a site, so `backup_canceled` goes to the
[instance log](#the-instance-log), never a site's. A reused API key (`api_key_reuse_detected`) goes to the log
of the key owner's site when the owner has exactly one active membership, and
to the default site's otherwise; the host the request named never decides,
since whoever presents the key chooses it. A key over a rate limit
(`api_key_rate_limited`) follows the same rule. A blocked address
(`ip_block_refused`) goes to the log of the site whose block list refused it.
A change to the platform's alert settings (`platform_alerts_changed`) goes to
the [instance log](#the-instance-log). So does a downloaded backup file (`backup_downloaded`):
the dump holds every site. So does a released backup hold
(`backup_hold_released`), for the same reason. So does signing everyone out on every site
(`all_sessions_revoked_everywhere`): it reaches every site at once, and a site's
log is readable by admins who are not platform admins. Each site it reached
then gets an entry of its own, `all_sessions_revoked_by_platform`, in its
own log, with its count and no person or address (#3487). A site is reached
when any row signed out was bound to it, whichever host the platform admin
was on.

## Event matrix: where each event comes from

This is the list a reviewer checks. "In txn" means the event is written inside
the same database transaction as the change, so it commits or rolls back with
it; "after commit" means best-effort once the change is committed, and a failure
never fails the sign-in or action it reports on (it is logged and counted, see
"Watching for failures").

All sites write through `KilnCMS.Security.Recorder` (`record/2` in txn,
`record_after_commit/2`, `record_sampled/2`), either via the Ash change
`KilnCMS.Security.Changes.Record` or the sign-in helpers in
`KilnCMS.Security.AuthEvents`.

| Event | Emit site (file: function or action) | Method |
|---|---|---|
| `sign_in` | `lib/kiln_cms_web/controllers/auth_controller.ex`: `establish_session/5`, through `complete_sign_in/3,4,5`. Every password, magic-link, SSO and post-second-factor browser sign-in ends here; `TwoFactorController` reaches it through `complete_sign_in/5` after a code and `establish_session/5` after a passkey at the prompt (#2247) | after commit; `method` from the strategy (`AuthEvents.method/1`); after the second factor, the first factor's, plus `second_factor` from the `:second_factor_method` metadata `KilnCMS.Accounts.SecondFactor` stamps on the verified account (`AuthEvents.signed_in/3`, #2826) |
| `sign_in` | `lib/kiln_cms_web/controllers/passkey_controller.ex`: `verify/2` | after commit; `method: "passkey"`, no `second_factor` (a passkey sign-in from the sign-in page is a sign-in of its own, not a second step) |
| `sign_in` | `lib/kiln_cms_web/controllers/api_auth_controller.ex`: `issue_token/4` (the headless token API, `sign_in/2` and `verify/2`) | after commit; `method: "password"`; after `verify/2`, also `second_factor` (`"totp"` or `"recovery"`) |
| `sign_in_failed` (wrong password) | `lib/kiln_cms/security/preparations/audit_sign_in.ex`, on `User` `:sign_in_with_password` (`lib/kiln_cms/accounts/user.ex`) | sampled, after commit; `method: "password"`, `reason: "invalid_credentials"` |
| `sign_in_failed` (human verification) | `audit_sign_in.ex`, when `ThrottleSignIn` refuses with `KilnCMS.Accounts.Errors.ChallengeRequired` (`KilnCMS.Challenge.Gate`) | sampled, after commit; `method: "password"`, `reason: "challenge_failed"` or `"challenge_unavailable"` |
| `sign_in_failed` (breached password) | `audit_sign_in.ex`, when `KilnCMS.Accounts.Preparations.CheckBreachedPasswordAtSignIn` refuses with `KilnCMS.Accounts.Errors.PasswordResetRequired` (#2407); written by `KilnCMS.Security.AuthEvents.sign_in_refused_breached/3` | unsampled, after commit, once in each site whose policy refused it, or once in the request's site when those can't be read (an empty `org_ids`, #3438); not charged to the failed-sign-ins alert; `method: "password"`, `reason: "breached_password"` |
| `sign_in_failed` (wrong code) | `lib/kiln_cms/accounts/second_factor.ex`: `check/3` (`audit_failure/4`), used by `TwoFactorController.create` and `ApiAuthController.verify`; and `check_passkey/3`, used by `TwoFactorController.passkey_verify` for a passkey refused at the prompt (#2247); written by `AuthEvents.second_factor_failed/3` | sampled; `method: "second_factor"`, `reason: "invalid_code"` (a refused passkey too), and `second_factor`: `"totp"` from `check/3` (a wrong recovery code included) or `"passkey"` from `check_passkey/3` (#2826) |
| `sign_in_failed` (held after a restore) | `lib/kiln_cms_web/controllers/auth_controller.ex`: `refuse_held/4`, and `lib/kiln_cms_web/controllers/api_auth_controller.ex`: `restore_held/2`, when `KilnCMSWeb.SecondFactorStepUp.decide/3` returns `{:refuse, :restore_held}` | sampled, after commit, through `AuthEvents.sign_in_failed/4`; `reason: "restore_held"`, `method` the first factor's (`"password"` on the headless API). The token the first factor minted is revoked |
| `sign_in_locked` (account, address) | `audit_sign_in.ex`, via `AuthEvents.password_locked/3`, when `ThrottleSignIn` refuses | after commit; `method: "password"`, `scope: "account"` or `"address"` |
| `sign_in_locked` (second factor at sign-in) | `lib/kiln_cms/accounts/second_factor.ex`: `check/3` or `check_passkey/3` on a denied budget | after commit; `scope: "second_factor"` |
| `sign_in_locked` (second factor in settings) | `lib/kiln_cms/accounts/changes/throttle_second_factor.ex`: on a denied budget (turning 2FA off, regenerating recovery codes); and `lib/kiln_cms/cms/changes/saver_verified_second_factor.ex`, when a code given to save the two-step sign-in requirement meets a denied budget (#2247) | after commit; `scope: "settings"` |
| `second_factor_enrolled` | `User` `:confirm_totp` (`lib/kiln_cms/accounts/user.ex`) | in txn; `kind: "totp"`; `proof` from `Changes.RequireEnrolmentProof`, which refuses the action first when the email proof is owed |
| `second_factor_removed` | `User` `:disable_totp`, and `lib/kiln_cms/accounts/changes/forget_prior_credentials.ex` on `User` `:accept_invitation_with_password` (#2453), `:reset_password_with_token` on an unconfirmed account and `:take_over_by_magic_link` (#2594) when the row it re-reads under lock had a confirmed factor | in txn; `kind: "totp"`; from a takeover, also `via` (`"invitation"`, `"password_reset"` or `"magic_link"`) and no person |
| `recovery_code_used` | `User` `:consume_totp_recovery_code` | in txn; `remaining` is the count left |
| `passkey_added` | `Accounts.Passkey` `:register` (`lib/kiln_cms/accounts/passkey.ex`) | in txn; `name`; `proof` as for `second_factor_enrolled` |
| `passkey_removed` | `Accounts.Passkey` `:destroy`, and `:forget_on_takeover` (#2453, #2594, from `Changes.ForgetPriorCredentials`, as `SystemActor.new(:account_takeover)`) | in txn; `name`; target is the owner; from a takeover, also `via` (`"invitation"`, `"password_reset"` or `"magic_link"`) and no person |
| `second_factor_reset` | `KilnCMS.Security.Changes.Record` on `User` `:reset_second_factor` (`lib/kiln_cms/accounts/user.ex`; the factors removed by `KilnCMS.Accounts.Changes.ResetSecondFactor`, the passkeys through `Passkey` `:forget_on_second_factor_reset` as `SystemActor.new(:second_factor_reset)`), called from the account's page under **Accounts** | in txn, twice: the site's log (tenant from the action context, of which the account is a member) and `scope: :instance`. If either cannot be written, the reset is rolled back. The owner's email is sent after the commit, and a failure to send it does not undo the reset or the events. A refused reset (nothing to reset included) records nothing. On the server (#3844): `KilnCMS.Accounts.Changes.RecordServerResetOnSites` on `User` `:reset_second_factor_from_server` writes one in each site the account belongs to, and `Record` the instance one, all in txn with `via: release` and no actor, beside a platform notice (`second_factor_reset_from_server`) to every platform admin; any of them failing rolls the reset back |
| `role_granted` / `role_revoked` | `lib/kiln_cms/security/changes/record_role_change.ex`, on `User` `:manage_access` and `OrgMembership` `:create`, `:update`, `:destroy`, `:raise_role_by_invitation` (`lib/kiln_cms/accounts/org_membership.ex`) | in txn; an edit that leaves the role alone (audiences, type scopes) writes nothing |
| `audiences_changed` | `lib/kiln_cms/security/changes/record_audience_change.ex`, on `OrgMembership` `:create`, `:update` and `:change_audiences` (`lib/kiln_cms/accounts/org_membership.ex`); the billing recompute (`lib/kiln_cms/billing/entitlements.ex`) marks its writes with the Ash context `kiln_billing: true` | in txn; nothing when the set is unchanged, for a create with no audiences, or for an upsert that met the row already there; not on `:erase` |
| `member_invited` | `Accounts.Invitation` `:invite` and `:resend` (`lib/kiln_cms/accounts/invitation.ex`), also reached through `:add_or_invite` | in txn; `role`, `resent`; tenant is the invitation's site |
| `invitation_revoked` | `Accounts.Invitation` `:revoke`, and `:retire` (#2452, from `Changes.RetirePendingInvitation` on `OrgMembership` `:update` and `:destroy`, and from `Invitations.AddOrInvite` when a direct add supersedes the invitation, both as `SystemActor.new(:invitations)`) | in txn (for a direct add, just after the membership commits); `role` is the invitation's tier; for `:retire`, the person is the admin who made the membership change or the add, or none when system code made it |
| `invitation_accepted` | `KilnCMS.Accounts.Invitations.honour/4` (#2575), from `Invitation` `:accept_existing` (`Invitations.AcceptExisting`) and `User` `:register_with_invitation` and `:accept_invitation_with_password` (`Changes.AcceptInvitation`), and from single sign-on for an address with no account (#2450): a site's own provider (`KilnCMS.Accounts.SiteSso.Admission`) and the operator's (`User` `:register_with_sso`, `Changes.RegisterWithSso`) | in txn, after the membership and the consume; `outcome` is `joined`, `raised` or `already_member`; `role` is the tier the invitee now holds; `via` is `link` (the mailed token) or `sso` (a single sign-on); `custom_role` is `not_applied` when the outcome is `already_member` and the invitation named a custom role the member does not hold (#3180), and absent otherwise; target is the invitation; a refused or rolled-back accept records nothing |
| `elevation_granted`, and `role_revoked` when cleared early or when a live admin grant is replaced by a lower one | `lib/kiln_cms/security/changes/record_elevation.ex`, on `User` and `OrgMembership` `:grant_temporary_role` | in txn; `minutes` until it lapses; `level`; `change: "grant_revoked"` on the `role_revoked` |
| `api_key_created` | `Accounts.ApiKey` `:create` and `:rotate` (`lib/kiln_cms/accounts/api_key.ex`) | in txn; `name`, `scope` (the key's `access`), `live_writes` from `:create`, and `via: "rotate"` from `:rotate`; `cidrs`, the count of `allowed_cidrs`, from both; never the key, its hash or its networks |
| `api_key_revoked` | `Accounts.ApiKey` `:revoke` and `:retire_rotated`; `:revoke` is also called by `Changes.ForgetPriorCredentials` (#2453) for each live key of an account an invitation takes over, with no person | in txn; only when the key was not already revoked; target is the key |
| `api_key_live_write` | `lib/kiln_cms/cms/changes/record_api_key_live_write.ex` (`KilnCMS.CMS.Changes.RecordApiKeyLiveWrite`), on the taxonomy resources' `:create` and `:update` (`use KilnCMS.CMS.Taxonomy`, `lib/kiln_cms/cms/taxonomy.ex`: `Tag`, `Category`, `TagGroup`) and on `CMS.ContentLink` `:create_link`, `:update_link` and `:destroy_link` (`lib/kiln_cms/cms/content_link.ex`) | in txn, through `KilnCMS.Security.Changes.Record`; only when the actor is an API-key user. Has an atomic form for `Category`'s atomic `:update`, and declines it when the row was not loaded (a bulk update, as the `/mcp` `update_*` tools run), since `from_*` is read off the row |
| `sso_config_changed` | `CMS.SiteSsoProvider` (every write, via the `audit: :sso_config` option of `use KilnCMS.CMS.OrgSettings`, `lib/kiln_cms/cms/site_sso_provider.ex`), and `CMS.SiteSsoDomain` `:add`, `:verify`, `:remove` (`lib/kiln_cms/cms/site_sso_domain.ex`) | in txn; never the issuer, client id, secret or domain |
| `org_setting_changed` | `lib/kiln_cms/cms/org_settings.ex`: the `use KilnCMS.CMS.OrgSettings` macro adds `Changes.RecordOrgSetting` to every write of every settings resource, and `CMS.IpBlockRule` `:create`, `:destroy` (`lib/kiln_cms/cms/ip_block_rule.ex`) | in txn; names the setting, never a value. The security log's own retention setting is not one of them: it records `security_log_retention_changed`. Also `CMS.FormSubmission` `:rename_key` (`lib/kiln_cms/cms/form_submission/rename_key.ex`, #2344), in txn with the rewrite, as `setting` `form_entries` with the two keys |
| `security_log_retention_changed` | `lib/kiln_cms/cms/changes/record_security_log_retention_change.ex`, on `CMS.SiteSecurityLog` `:save`, `:update` and `:destroy` (the `audit: {:change, ...}` option of `use KilnCMS.CMS.OrgSettings`), reached through `KilnCMS.Security.set_retention_days/2` from the security log page | in txn, for every write, a person's or one with no actor. The row as it stood is read and locked in the same transaction; if it cannot be read the write fails. A write that shortens the window in force also writes the site notice and, when the site has member admins, the platform notice, in the same transaction; if either cannot be written the write and its event roll back. The notices do not depend on the event: they are written when the event is skipped (an actor being erased) |
| `ip_auto_blocked` | `lib/kiln_cms/security/scanner_guard.ex`, after the guard's `CMS.IpBlockRule` `:create` succeeds, via `Recorder.record_after_commit/2` | outside the transaction, off the request path; skipped when the guard is off, the cap is reached or a recent sign-in from the address exists |
| `session_idle_expired` | `lib/kiln_cms/accounts/idle_timeout.ex`: `check/3`, once the expiring UPDATE matched the row (a racing tab that kept the session awake records nothing). Reached from `KilnCMSWeb.Plugs.IdleTimeout` (requests, remember-me), `KilnCMSWeb.IdleSession` (open pages) and, through `check_row/3`, `KilnCMSWeb.CollabSocket.session_refused?/3` (the collab connect and `KilnCMSWeb.CollabChannel`'s re-check) | after commit; tenant is the site the request was on; target type `session`, no target id |
| `all_sessions_revoked` | `lib/kiln_cms/accounts/sign_out_all.ex`: `run/3`, the `:sign_out_all` action of `CMS.SiteSessionPolicy` | in txn, with the revocation and the watermark: if the event cannot be written nothing is signed out |
| `socket_session_ended` | `lib/kiln_cms_web/graphql_socket.ex`: `record_session_ended/1`, when the signed-in socket's own re-check (`SocketSession.verdict/2`) returns `:signed_out` and closes the socket | sampled, after commit, in the socket process (outside any transaction); tenant is the site the socket connected to; the user id is captured at connect and the row resolved fresh at emit (an account anonymized mid-socket is not logged with a stale email); target type `session`, no target id; no jti (it would leak the session id into an event that names the session only by type); `surface: "gql"` |
| `admin_access_refused` | `KilnCMSWeb.AdminAllowlist.record_refusal/4`, called from `lib/kiln_cms_web/plugs/admin_allowlist.ex` (`surface` `http` or `api`) and from `lib/kiln_cms_web/admin_allowlist.ex`: the LiveView `on_mount` (`live`) and `check_connect/3`, from the collab socket's `connect/3` in `lib/kiln_cms_web/channels/collab_socket.ex` (`collab`) | sampled, after commit; only for an address not on the list, never for a list that could not be read |
| `admin_allowlist_changed` | `lib/kiln_cms/cms/changes/record_admin_allowlist_change.ex`, on `CMS.SiteAdminAllowlist` `:save` and `:update` (the `audit: {:change, ...}` option of `use KilnCMS.CMS.OrgSettings`) | in txn; only when the actor is a user. The previous list is read in the same transaction; if it cannot be read the save fails. A lapse (`state` `lapsed`, #3941) is written by `lapse_pending_admin_allowlist.ex` under the row's lock, with no actor: on `:lapse_pending`, run by `KilnCMS.Security.AdminAllowlistLapseWorker`, and on a `:save`, `:discard_pending` or `:operator_override` that clears a list already lapsed |
| `admin_allowlist_confirmed` | `lib/kiln_cms/cms/changes/confirm_pending_admin_allowlist.ex`, on `CMS.SiteAdminAllowlist` `:confirm_pending`, run by `KilnCMSWeb.AdminAllowlistController` (`POST /editor/admin-allowlist/confirm`) | in txn; only when the actor is a user. The discard (`:discard_pending`, `discard_pending_admin_allowlist.ex`) records `admin_allowlist_changed` the same way, only when a live pending list was dropped |
| `admin_allowlist_overridden` | `lib/kiln_cms/cms/changes/operator_override_admin_allowlist.ex`, on `CMS.SiteAdminAllowlist` `:operator_override`, run by `KilnCMS.Release.admin_allowlist/1` | in txn: if the event cannot be written the list does not change |
| `sign_in_unlock_requested` | `lib/kiln_cms/accounts/sign_in_unlock.ex`: the request's background task, via `AuthEvents.sign_in_unlock_requested/2`, once `SendSignInUnlock` has queued the mail | after commit, off the request path; tenant is the site the request was made on; `surface: "browser"`, or `"api"` when `KilnCMS.Accounts.RecoveryRequest` put `recovery_surface: "api"` in the context |
| `sign_in_unlocked` | `sign_in_unlock.ex`: `redeem/2`, once the counter was cleared and then the token's atomic revoke succeeded (`AuthEvents.sign_in_unlocked/3`); also when the revoke failed for a reason other than a concurrent redeem, since the pause was lifted (#2511) | after commit; `was_locked` |
| `sign_in_unlock_refused` | `sign_in_unlock.ex`: `redeem/2` on every refusal, including the loser of two concurrent redeems and a counter clear the store could not take (`unavailable`, #2511) (`AuthEvents.sign_in_unlock_refused/3`) | sampled, after commit; `reason` |
| `sign_in_pause_lifted` | `lib/kiln_cms/accounts/admin_sign_in_unlock.ex`: the run of `User` `:lift_sign_in_pause`, once `AccountThrottle.unlock/1` succeeded (`AuthEvents.sign_in_pause_lifted/5`) | after commit; tenant is the site in the action context, of which the account is a member; `was_locked` |
| `registration_confirmed` | `lib/kiln_cms/accounts/changes/announce_pending_registration.ex`, on every `User` update that confirms an unconfirmed account (`:confirm_new_user`, `:reset_password_with_token`, `:accept_invitation_with_password`, …): the applicant's `:pending` memberships read after the commit (on `:confirm_new_user`, after `Registrations.requeue_expired/1` has put expired rows back), one event per site. Also `KilnCMS.Accounts.Registrations.requeue_own/3`, behind `/account`'s **Ask to be considered again** (#2515), once for the re-queued row's site | after commit, best effort (`record_after_commit/2`): a failed write never fails the confirmation or the re-queue |
| `member_registered` | `lib/kiln_cms/security/changes/record_registration.ex`, on `OrgMembership` `:register_member` (`lib/kiln_cms/accounts/org_membership.ex`), from `Changes.QueueRegistration` inside `User` `:register_with_password` and from `SiteSso.Admission` | in txn; `method`; tenant is the membership's site |
| `registration_queued`, `registration_approved`, `registration_rejected` | `lib/kiln_cms/security/changes/record_registration.ex`, on `OrgMembership` `:queue_registration` (from `Changes.QueueRegistration` inside `User` `:register_with_password`, and from `SiteSso.Admission` for a site single sign-on account with no membership there), `:approve_registration`, `:approve_registration_by_invitation` (from `Invitations.grant_membership/4` when an invitation is accepted, and from `Invitations.AddOrInvite`), `:reject_registration` (also once per row from `KilnCMS.Accounts.Registrations.bulk_reject/3`, which sets `bulk`) and `:expire_registration` (once per row from `KilnCMS.Accounts.Registrations.expire_unconfirmed/2`, run by `KilnCMS.Accounts.Registrations.ExpiryWorker` as the `:registration_expiry` system actor; sets `expired`, `outcome` `kept`) and `:requeue_expired_registration` (`registration_queued` with `requeued`: from `KilnCMS.Accounts.Registrations.requeue_expired/1` as the `:registration_expiry` system actor, after `Changes.AnnouncePendingRegistration`'s `:confirm_new_user`, and from `Registrations.requeue_own/3` as the applicant) (`lib/kiln_cms/accounts/org_membership.ex`) | in txn; tenant is the membership's site |
| `backup_canceled` | `KilnCMS.Security.Changes.Record` on `Backups.Run` `:cancel`, `:cancel_resume` and `:cancel_resend` (`lib/kiln_cms/backups/run.ex`), called from the Backups page | in txn, with the cancel: if the event cannot be written the backup is not canceled; `scope: :instance`, so it goes to the instance log (`KilnCMS.Security.InstanceEvent`) |
| `backup_schedule_created`, `backup_schedule_changed`, `backup_schedule_deleted` | `KilnCMS.Security.Changes.Record` on `Backups.Schedule` `:create`, `:update` and `:destroy` (`lib/kiln_cms/backups/schedule.ex`; metadata from `KilnCMS.Backups.Schedule.Audit`), called from the Backups page's Schedule tab and a release console | in txn, with the write: if the event cannot be written the schedule does not change; `scope: :instance`; `changed` only when a field's value changed |
| `backup_destination_created`, `backup_destination_changed`, `backup_destination_deleted`, `backup_destination_tested`, `backup_destination_adoptions_changed` | `KilnCMS.Security.Changes.Record` on `Backups.DestinationConfig` `:create`, `:update`, `:reorder` (as `backup_destination_changed`), `:destroy`, `:record_test_result` and `:adopt_directories` (`lib/kiln_cms/backups/destination_config.ex`; metadata from `KilnCMS.Backups.DestinationConfig.Audit`), called from the Backups page's Destinations tab and a release console | in txn, with the write: if the event cannot be written the destination does not change; `scope: :instance`; `backup_destination_changed` only when something changed. `backup_destination_tested` is written with the test's result once the adapter call has returned; the write runs as the `:backups` system actor, and the admin who pressed **Test** is the event's person |
| `backup_destination_host_key_trusted` | `KilnCMS.Security.Changes.Record` on `Backups.DestinationConfig` `:trust_host_key` (`lib/kiln_cms/backups/destination_config.ex`; metadata from `DestinationConfig.Audit`'s `host_key_trusted`), called from the Destinations tab's **Trust this key** and a release console | in txn, with the write: if the event cannot be written the key is not trusted; `scope: :instance` |
| `backup_destination_host_key_mismatch` | `lib/kiln_cms/backups/destination/sftp/host_key_alert.ex`: `mismatch/4`, called by `KilnCMS.Backups.Destination.Sftp` when a connection's host key check fails | best-effort, outside the adapter's call result: claimed first with `ThrottleStore.hit/5` (one per destination per hour, cluster-wide), then `Recorder.record/2` and the `backup_host_key_changed` alert claim in one transaction; a failure is logged and the destination fails all the same; `scope: :instance` |
| `sign_in_velocity_exceeded` | `lib/kiln_cms/security/sign_in_velocity_alert.ex`: `check/1`, called from `KilnCMS.Accounts.Preparations.ThrottleSignIn`'s `after_transaction` hook with the totals `KilnCMS.Accounts.SignInVelocity.record_failure/2` returned for a credential failure | best-effort, after the sign-in's transaction: one crossing per node and window passes `KilnCMS.Security.AlertTrips`, then a first-seen claim (`ThrottleStore.hit/5`, limit one) picks one across nodes; then `Recorder.record/2` and the `sign_in_velocity` alert claim (`AlertGate`, an hour's window) in one transaction; a failure is logged ("Security alerts: the failed sign-in signal was not recorded (...)") and the sign-in is unaffected; `scope: :instance` |
| `backup_downloaded` | `KilnCMS.Backups.Run.Actions.Download` on `Backups.Run` `:download` (`lib/kiln_cms/backups/run/actions/download.ex`, through `KilnCMS.Backups.download/4`), called only by `KilnCMSWeb.BackupDownloadController` immediately before it sends the file; the page's click runs `:check_download`, which records nothing | `Recorder.record/2` outside any transaction, as the last check: the controller gets the file's path only once the event is written, and anything else (an error, or `:skipped` while the admin's erasure runs) is `503` `audit_failed` with nothing sent. Written before the send, so a file that fails the re-check just before `send_file` leaves an event for bytes not sent, with a warning in the server log; `scope: :instance` |
| `backup_rescanned` | `KilnCMS.Backups.Rescan` (`lib/kiln_cms/backups/rescan.ex`), on `Backups.Run` `:rescan` through `KilnCMS.Backups.rescan/2`, called by the Backups page with the request context and by `bin/backup rescan` as `Backups.system/0` | `Recorder.record/2` in the transaction that writes the found rows: anything but a written event rolls them back and answers `:audit_failed`. The local import's rows are committed before it. A rescan that fails writes its event (`outcome` `failed`) outside a transaction; `scope: :instance` |
| `backup_hold_released` | `lib/kiln_cms/backups/operation_hold/changes/record_release.ex`, on `Backups.OperationHold` `:release` (`lib/kiln_cms/backups/operation_hold.ex`), called from the Backups page with the request context | in txn, with the release, through `Recorder.record/2`: if the event cannot be written, or it returns `:skipped`, the hold is not released; if the job that removes the hold's `.keep` can't be queued, the event rolls back with the release; `scope: :instance` |
| `api_key_reuse_detected` | `lib/kiln_cms/accounts/api_key_reuse.ex`: `check/2`, called by `KilnCMSWeb.ApiKeyRotationController` with the request context, after the lineage's live keys are revoked | `Recorder.record/2` outside any transaction, with `alert_required: true`: if its `api_key_abuse` alert cannot be claimed the event is not written either, and when the event is not written the platform admins get the plain reuse email instead |
| `ip_block_refused` | `lib/kiln_cms/security/blocked_ip_alert.ex`: `note/5`, called by `KilnCMSWeb.Plugs.IpBlock` (`surface` `http`) and by `KilnCMSWeb.IpBlock.check_connect/2`, from its LiveView `on_mount` (`live`) and the `/ws/gql`, `/ws/collab` and `/ws/bridge` connects (`gql`, `collab`, `bridge`), with the rule and source `IpBlocklist.match/2` returned. Never by `IpBlocklist.blocked?/2`, which the scanner guard also asks | sampled, after commit, off the request path (a task under `KilnCMS.TaskSupervisor`); in-memory gates first; `request: nil`, so no IP or user agent |
| `api_key_rate_limited` | `lib/kiln_cms/security/api_key_trip.ex`: `note/2`, called from the refusal branch of `KilnCMSWeb.Plugs.RateLimit` and `KilnCMSWeb.Plugs.GraphqlBatchLimit` for the `api`, `gql`, `media_upload`, `media_transform`, `plugin_endpoint`, `preview_api` and `unlock` buckets, from `KilnCMSWeb.MediaTransformController` for `media_render` and from `KilnCMSWeb.FeedStream.JoinBudget` for `feed_join` (#2809) | sampled, after commit, off the request path; only for a key in the node's verified-key cache (filled by `KilnCMSWeb.Plugs.ApiKeyAuth` and, on `/mcp`, by `KilnCMSWeb.Plugs.RememberApiKey` after `KilnCMSWeb.Plugs.RequireApiKey` verified the key), reloaded and still valid; tenant from `ApiKeyTrip.owner_org_id/1`; `user: nil` |
| `api_key_network_refused` | `lib/kiln_cms/security/api_key_network.ex`: `refuse/3`, called from `KilnCMSWeb.Plugs.ApiKeyAuth.verify_key/3` (`api`), `KilnCMSWeb.ApiKeyRotationController` (`rotate`) and `KilnCMSWeb.BridgeSocket` (`bridge`) | sampled, after commit, off the request path; gated per node by `KilnCMSWeb.RateLimit` to one per key per alert window; tenant from `ApiKeyTrip.owner_org_id/1`; `user: nil` |
| `platform_alerts_changed` | `KilnCMS.Security.Changes.Record` on `Security.PlatformAlertSettings` `:save` (`lib/kiln_cms/security/platform_alert_settings.ex`), called from the Security alerts page | in txn, with the save: if the event cannot be written the setting does not change; `scope: :instance`. A save that turns a kind off also writes a platform notice in the same transaction (`Changes.NoticePlatformAlertSettings`, #2811); if the notice cannot be written, the event rolls back with the save |
| `all_sessions_revoked_everywhere` | `lib/kiln_cms/accounts/sign_out_everyone.ex`: `run/3`, the `:sign_out_everyone` action of `Accounts.InstanceSessions`, called from `/editor/sessions` | in txn, with the revocation: if the event cannot be written, or `Recorder.record/2` returns `:skipped`, nothing is signed out (`Accounts.Errors.SignOutNotRecorded`); `scope: :instance`. The platform notice is written after it in the same transaction (`AlertGate.insert_platform_notice!/1`, #3487); if the notice cannot be written, the event rolls back with the sign-out (`Accounts.Errors.SignOutNotAnnounced`) |
| `restore_hold_approved` | `KilnCMS.Security.Changes.Record` on `User` `:approve_restore_hold` (`lib/kiln_cms/accounts/user.ex`; the hold lifted by `KilnCMS.Accounts.Changes.ApproveRestoreHold`), called from the account's page under **Accounts** | in txn, with the approval: if the event cannot be written the account stays held; `scope: :instance`. The password-link email is sent after the commit, and a failure to send it does not undo the approval or the event |
| `all_sessions_revoked_by_platform` | `lib/kiln_cms/accounts/sign_out_everyone.ex`: `after_commit/3`, from the same `run/3`, one per site in `Sessions.revoke_everywhere/1`'s `by_site`, via `Recorder.record_after_commit/2` with `user: nil` and no request | after commit, best effort, in the eviction task under `KilnCMS.TaskSupervisor` after eviction (inline when the task cannot be started; a raising eviction does not skip it). One site's failure costs only that site's entry. Lost if the node stops between the commit and the task |
| `second_factor_policy_changed` | `lib/kiln_cms/cms/changes/record_second_factor_policy_change.ex`, on `CMS.SiteSecondFactorPolicy` `:save` and `:update` (the `audit: {:change, ...}` option of `use KilnCMS.CMS.OrgSettings`) and on `:operator_override`, run by `KilnCMS.Release.second_factor_requirement_off/1` | in txn: if the event cannot be written the setting does not change. Only for a user actor (`via: "admin"`) or the override (`via: "console"`, no person); the row as it stood is read in the same transaction (`Changes.StampSecondFactorRequirement`), and if it cannot be read the write fails |
| `second_factor_required` | `lib/kiln_cms/security/auth_events.ex`: `second_factor_required/4`, called by `KilnCMSWeb.SecondFactorGate.sign_in_destination/3` (every completed browser sign-in, `browser`, `not_enrolled`), `KilnCMSWeb.AuthController` (`passkey_host`) and `KilnCMSWeb.ApiAuthController.sign_in/2` (`api`) | after commit, once per sign-in; only when the request resolved a site |
| `webhook_secret_rotated` | `CMS.WebhookEndpoint` `:rotate_secret` (`lib/kiln_cms/cms/webhook_endpoint.ex`), called by `KilnCMSWeb.WebhookLive` with the page's request context | in txn (a rotation that cannot be logged rolls back); `format`; never the secret or the URL |
| `webhook_endpoint_changed` | `lib/kiln_cms/security/changes/record_webhook_endpoint_change.ex`, on `CMS.WebhookEndpoint` `:create`, `:update` and `:destroy` (`lib/kiln_cms/cms/webhook_endpoint.ex`), called by `KilnCMSWeb.WebhookLive` with the page's request context | in txn; an update only when the URL, `active` or the set of events changed; never the URL or the secret |
| `role_field_grants_changed` | `lib/kiln_cms/security/changes/record_role_field_grants.ex`, on `Accounts.Role` `:create`, `:update` and `:destroy` (`lib/kiln_cms/accounts/role.ex`), called by `KilnCMSWeb.TeamLive` with the page's request context and by `KilnCMS.CMS.FieldGrantSync` (the import, with no IP address or user agent) | in txn, so an import's dry run leaves none; nothing when both maps are unchanged; tenant is the role's site |
| `member_field_grants_changed` | `lib/kiln_cms/security/changes/record_member_field_grants.ex`, on `Accounts.OrgMembership` `:create`, `:update` and `:destroy` (`lib/kiln_cms/accounts/org_membership.ex`), called by `KilnCMSWeb.TeamLive` with the page's request context, and on `Accounts.User` `:manage_access` (`lib/kiln_cms/accounts/user.ex`) | in txn; nothing when both maps are unchanged, nor for a create that met the membership already there; tenant is the membership's site, and for an account the request's, else the default site |
| `member_custom_role_changed` | `lib/kiln_cms/security/changes/record_member_custom_role.ex`, on `Accounts.OrgMembership` `:create`, `:update`, `:destroy`, `:approve_registration_by_invitation` and `:raise_role_by_invitation` (`lib/kiln_cms/accounts/org_membership.ex`), and `lib/kiln_cms/security/changes/record_custom_role_deletion.ex`, on `Accounts.Role` `:destroy` (`lib/kiln_cms/accounts/role.ex`), whose foreign key clears the role from its members | in txn (a change or a deletion that cannot be logged rolls back); the previous role is read from the row under its lock; nothing when the custom role is unchanged, nor for a create that met the membership already there; tenant is the membership's site |
| `content_exported` | `lib/kiln_cms_web/controllers/content_export_controller.ex`: `stream/5` (through `record/3`), for `GET /editor/content/export.csv` and `export.json`, with the request's context | after commit, best effort, once the stream ends: finished, the client gone, or raised (the raise is caught, recorded and re-raised unchanged, so the download still ends unfinished). Rows are counted as each page is sent, so an aborted entry has the rows that left. A failed write is logged and counted, never a failed download. Not written for a refusal before the stream or a `HEAD`, and lost if the connection process is killed mid-stream |
| `form_entries_exported` | `lib/kiln_cms_web/controllers/form_entries_export_controller.ex`, for `GET /editor/forms/:id/entries/export.csv`, with the request's context | after commit, best effort, once the download ends: finished, or the client gone. A failed write is logged and counted, never a failed download. Not written for a refusal or a `HEAD` |
| `form_file_downloaded` | `lib/kiln_cms_web/controllers/form_file_download_controller.ex`, for `GET /editor/forms/:id/entries/:entry_id/files/:file_id`, with the request's context | after commit, best effort, once the file is read from its store and before it is sent. A failed write is logged and counted, never a failed download. Not written for a refusal, a missing file or a `HEAD` |
| `governance_exported` | `lib/kiln_cms_web/controllers/governance_controller.ex`, for `GET /editor/governance/:type/:id/export.json` and `export.csv`, and `GET /editor/governance/health.csv`, with the request's context | after commit, best effort, once the answer is sent or breaks off. Not written for a refusal or a `HEAD` |
| `translations_exported` | `lib/kiln_cms_web/controllers/translations_export_controller.ex`, for `GET /editor/translations/export.xlf`, with the request's context | after commit, best effort, once the answer is sent or breaks off. A failed write is logged and counted, never a failed download. Not written for a refusal or a `HEAD` |
| `security_log_exported` | `lib/kiln_cms_web/controllers/security_log_export_controller.ex`, for `GET /editor/security-log/export.csv` (the site's log) and `GET /editor/instance-security-log/export.csv` (the instance log), with the request's context | after commit, best effort, once the download ends: finished, the client gone, or a read that raised (recorded and re-raised). Not written for a refusal or a `HEAD` |
| `updater_credential_minted` | `KilnCMS.Security.Changes.Record` on `Security.UpdaterCredential` `:mint` (`lib/kiln_cms/security/updater_credential.ex`) | in txn, with the credential: if the event cannot be written no credential is stored; `scope: :instance` |
| `updater_credential_revoked` | `KilnCMS.Security.Changes.Record` on `Security.UpdaterCredential` `:revoke` | in txn, with the revoke; only when the credential was not already revoked, judged on the locked row; `scope: :instance` |
| `updater_credential_network_refused` | `lib/kiln_cms/security/updater_auth.ex`, called from `KilnCMSWeb.Plugs.UpdaterAuth` on the three `/api/updater` routes | after commit, off the request path; recorded at most once per credential per alert window on each server (`KilnCMSWeb.RateLimit`, per node); `scope: :instance`; `user: nil` |
| `provenance_key_rotated` | `KilnCMS.Security.Changes.Record` on `Provenance.SigningKey` `:rotate` (`lib/kiln_cms/provenance/signing_key.ex`), called through `KilnCMS.Provenance.MlDsaKey.rotate/2` by `KilnCMSWeb.ContentSigningLive` with the page's request context and by `KilnCMS.Release.rotate_provenance_signing_key/1` as `SystemActor.new(:release_provenance_keys)` | in txn, with the new key and the old one's retirement: if the event cannot be written the old key stays active; `scope: :instance`; `via: release` and no person from a shell |
| `provenance_key_forgotten` | `KilnCMS.Security.Changes.Record` on `Provenance.SigningKey` `:forget`, called through `KilnCMS.Provenance.MlDsaKey.forget/2` by the same page and by `KilnCMS.Release.forget_provenance_signing_key/1` | in txn, with the delete, judged on the locked row; `scope: :instance`; `via: release` and no person from a shell |
| `provenance_key_trusted` | `KilnCMS.Security.Changes.Record` on `Provenance.Settings` `:trust` (`lib/kiln_cms/provenance/settings.ex`), called by `KilnCMS.Release.trust_provenance_rsa_key/1`, and on `Mail.Settings` `:trust_dkim`, called by `trust_dkim_key/1`, both as `SystemActor.new(:release_provenance_keys)` | in txn, with the seal, judged on the locked row: if the event cannot be written the key stays refused; `scope: :instance`; always `via: release` and no person |
| `upgrade_requested` | `KilnCMS.Security.Changes.Record` on `Security.UpgradeRequest` `:request` (`lib/kiln_cms/security/upgrade_request.ex`) | in txn, with the request: if the event cannot be written no request is stored; `scope: :instance` |
| `upgrade_request_cancelled` | `KilnCMS.Security.Changes.Record` on `Security.UpgradeRequest` `:cancel` | in txn, with the cancel; `scope: :instance` |
| `upgrade_request_claimed` | `KilnCMS.Security.Changes.Record` on `Security.UpgradeRequest` `:claim`, run with the updater's credential as the actor | in txn, with the claim; `scope: :instance`. Not written for a claim answered with the row as it stood (the same claim id again) |
| `upgrade_request_expired` | `KilnCMS.Security.Changes.Record` on `Security.UpgradeRequest` `:expire`, run by `KilnCMS.Security.UpgradeRequestSweepWorker` and by `:request` (`lib/kiln_cms/security/upgrade_request/changes/take_slot.ex`) before it inserts, both as `Security.upgrades_system/0`; and on `:release`, run only by `Security.UpdaterCredential` `:revoke` (`lib/kiln_cms/security/updater_credential/changes/revoke.ex`) as `Security.upgrades_system/0` | in txn, with the row's move to `expired`; from `:request`, in the new request's transaction; from `:revoke`, in the revoke's transaction, with `updater_credential_revoked`; `scope: :instance` |
| `upgrade_request_closed` | `KilnCMS.Security.Changes.Record` on `Security.UpgradeRequest` `:close`, run only by `Security.UpgradeReport` `:report` (`lib/kiln_cms/security/upgrade_report/changes/receive.ex`) as `Security.upgrades_system/0` | in txn, with the report: the request's close, this event, the report and `upgrade_report_received` commit together or not at all; `scope: :instance` |
| `upgrade_report_received` | `lib/kiln_cms/security/upgrade_report/changes/receive.ex`, on `Security.UpgradeReport` `:report`, through `Recorder.record/2` | in txn, with the report: if the event cannot be written the report is not stored; `scope: :instance` |
| `form_entries_deleted` | `CMS.FormSubmission` `:prune_expired` (`lib/kiln_cms/cms/form_submission/prune_expired.ex`), run daily for every form by `KilnCMS.Forms.RetentionWorker` as the `:form_retention` system actor, and `:erase_by_email` (`lib/kiln_cms/cms/form_submission/erase_by_email.ex`), called by `KilnCMSWeb.FormSettingsLive` | erasure: in txn with the delete (a delete that cannot be logged rolls back). Retention: one event per form per run, written after its batches of 1,000 (each its own transaction, #3813) with their sum, and also when a batch fails part-way, with what went before it; only when it deleted something. Never the address or entry data |
| `form_entry_held_wrong_host` | `lib/kiln_cms/forms/wrong_host_hold.ex` (`KilnCMS.Forms.WrongHostHold.record/1`), called by `KilnCMS.Forms.submit/3` after it stores an entry whose `challenge` is `wrong_host` | after the entry is stored, best effort: a failure is logged and never reaches the visitor. A read for the form's existing event first; only when there is none, a transaction takes a per-form advisory lock, reads again and records with `alert_required: true`, so concurrent first holds on any nodes record one, and if the alert cannot be claimed the event is not written either and the form's next such hold tries again (#4097). Never the submitter's address |
| `form_check_unusable` | `lib/kiln_cms/challenge/unusable_settings.ex` (`KilnCMS.Challenge.UnusableSettings.record/3`), called by `KilnCMS.Challenge.Gate.form/3` when a check finds the site's settings unusable, and by `Gate.files_refused/1` when `KilnCMS.Forms.submit/3` refuses a form's files | before the entry is stored, best effort: a failure is logged and never reaches the visitor. The settings row is read again first, and nothing is recorded when it was saved after the check began, is no longer in force, or decrypts or has its provider again. Then a read for the site's event since the last save; only when there is none, a transaction tries a per-site advisory lock (a submission that doesn't get it records nothing), reads both again and records with `alert_required: true`: if the alert cannot be claimed the event is not written either, and the next submission tries again |

`org_setting_changed` covers every resource built with `use
KilnCMS.CMS.OrgSettings`, so a new settings resource cannot forget it:
`CMS.FeedSettings`, `FormSpamSettings`, `SiteAiProvider`, `SiteBotBudgets`, `SiteBranding`,
`SiteChallengeSettings`, `SiteCodeInjection`, `SiteCompliance`, `SiteEditorialSettings`,
`SiteEmbedSettings`, `SiteFormRedirects`, `SiteLinkCheck`, `SiteLocaleSettings`, `SiteMailRelay`,
`SiteMeilisearch`, `SitePasswordPolicy`, `SiteRegistration`, `SiteRobots`, `SiteSafetyFields`, `SiteSecurityAlerts`,
`SiteSecurityTxt`, `SiteSessionPolicy`, `SiteStorage`, `SiteVapidKey` and
`Federation.SiteFederation`. (`SiteSsoProvider` is the exception that records
`sso_config_changed` instead, `SiteAdminAllowlist` the one that records
`admin_allowlist_changed`, `SiteSecondFactorPolicy` the one that records
`second_factor_policy_changed`, and `SiteSecurityLog` the one that records
`security_log_retention_changed`.)

For `SiteFormRedirects` (#2264), the event records only that the
`site_form_redirects` setting changed, not its list or the old value.
Changing a form's own `redirect_url` is not an event.

Only a person's write is an event. `RecordOrgSetting` skips a write with no
user as its actor (the VAPID key generated on first use, a federation sync, a
seed), because no one took that decision. The org-setting events are only
complete for writes whose caller passed the request context: the console pages
do. A write from a script or `iex` carries no IP address or user agent; it is
recorded as long as it names a user actor and a tenant.

### Not recorded, and why

| Thing | Status | Reason |
|---|---|---|
| Plugin install or enable | Not applicable | Plugins are compiled into the release; there is no runtime path that installs or enables one, so there is nothing to hook. A change shows up as a deploy. |
| The instance's first admin, created at `/setup` (`User` `:bootstrap_admin`) | Not recorded | The action creates the account with its role already set; it is not a role change through `:manage_access`, so no `role_granted` is written and no `new_admin` alert raised. It runs only while the instance has no admin at all (`KilnCMS.Accounts.Checks.NoAdminExists`), so there is no earlier admin to alert or to read the log. |
| Accounts `priv/repo/seeds.exs` creates on a fresh database (`ADMIN_EMAIL`, `EDITOR_EMAIL`) | Not recorded | While the instance has no admin at all, the script writes both accounts with their roles already set, as `/setup` does: there is no earlier admin to alert or to read the log. On an instance that already has an admin, each account the script adds is recorded as `role_granted` in the default site's log, raised from `viewer` with no person, and a new admin raises the platform `new_admin` alert (#3320). The script never changes the role of an account that exists. |
| The staging admin a scrub creates (`KilnCMS.Staging.Scrub`, `STAGING_ADMIN_EMAIL`) | Not recorded | The scrub writes the account with `Ash.Seed`, after it has anonymized every real account and purged both security logs and the pending alerts. The clone has no history left to add the event to and no one who could receive an alert. See [staging-environments.md](staging-environments.md). |
| Remember-me sign-in | Not recorded | A valid remember-me cookie is turned into a session by the read plug (`store_in_session/2`), which never passes through `AuthController.complete_sign_in/4`. The original sign-in that issued the cookie is recorded. |
| Failed magic-link, SSO and passkey sign-ins | Not recorded | Only the password action (`:sign_in_with_password`) and the second-factor prompt have an audit hook. The other strategies do not have a point where a refusal is observed. The successful ones are recorded (`sign_in` with `method`). A passkey refused *at the second-factor prompt* is recorded, as a wrong code is (#2247). |
| Sign-in with a token (`:sign_in_with_token`) | Not recorded | Not audited: no hook. |
| Temporary elevation lapsing | Not recorded | `OrgMembership` `:expire_role_grant` and `User` `:expire_role_grant` clear a dead column. Expiry is a comparison, not an act; `elevation_granted` already carried the end time (`minutes`). |
| Erasing a user | Not recorded as an event | `User` `:anonymize` forces the role through a different action and writes no event, and the recorder refuses any event whose acting user is the one being erased. The erasure scrubs the log instead (below). |
| Changing a member's type scopes, or an account's account-wide audiences | Not recorded | Only a changed role or changed audiences on a membership (`audiences_changed`, #3395) are. An `OrgMembership` `:update` that leaves `role` and `audiences` alone writes nothing, and neither does `User` `:manage_access` setting `User.audiences`, which no access check reads. |
| A custom field rename that moves the grants naming the field | Not recorded | `KilnCMS.CMS.Changes.RenameFieldReferences` rewrites role, membership and account grants from the old name to the new as a system write in SQL. It is upkeep of a name: nobody may do more or less than before. That includes the copy of an account's own list it can put on a membership (#3903): the member's grants on the site are the same, but the list then shows as set on the member. |
| A custom role's type scopes, name or description | Not recorded | `role_field_grants_changed` covers `field_grants` and `field_read_grants` only, not `editable_types` or `readable_types`. |
| Webhook endpoints a staging scrub switches off (`KilnCMS.Staging.Scrub`) | Not recorded | The scrub updates them in SQL and purges the security log. |
| A webhook endpoint Kiln switched off after repeated failures ([Auto-disable](webhooks.md#auto-disable)) | Not recorded | It is the delivery pipeline's doing, not a person's. The endpoint's row on **Webhooks** shows it, and one that was receiving security alerts raises a [silencing notice](security-alerts.md#silencing-notices). An admin switching it back on is recorded. |
| Audiences cleared by erasure | Not recorded | `OrgMembership` `:erase` clears them without an event, as it lowers the role; the erasure scrubs the log instead (below). |
| An invitation pruned | Not recorded | The daily `:prune_expired` sweep removes rows long past expiry, which no one decided. An accepted invitation is recorded as `invitation_accepted` (#2575), and one retired by a membership change or a direct add as `invitation_revoked`. |
| A session signed out by an earlier "sign out everyone" when it is next used | Not recorded | A session that recorded no site (signed in before #2246) is caught later, on its next use on the site. `all_sessions_revoked` already records the decision; the late catch is its consequence. |
| Who signed a site's people out with **Sign out everyone on every site**, and from where | Not in the site's log | The site's `all_sessions_revoked_by_platform` says only that it happened and how many. `all_sessions_revoked_everywhere` in the instance log, which only platform admins read, names the admin and the address, and is the record. |
| A session used on another site's host | Not recorded | The cookie was copied; it is served signed out there and nothing is written to it. |
| Identity-provider links and push devices removed when an invitation takes over an unconfirmed account | Not recorded | There is no event type for either, and none is recorded when one is made. The second factor, passkeys and API keys removed by the same takeover are recorded (#2453). |
| An unlock request that mails nothing, or opening an unlock link | Not recorded | A request for an unknown, unpaused or non-member address is answered like any other and leaves no trace, so the log names no address that was not mailed. Opening the link only shows a button; mail scanners do it too. |
| A content-list export refused before it streams (403 not an editor or a type you cannot author, 400 a bad selection, 413 over the row cap, 429 over the rate limit), or a `HEAD` request for one | Not recorded | No content left the server: the refusal comes before the first byte and `HEAD` answers with headers only. Only a download that started streaming writes `content_exported`. |
| A content-list export whose connection process is killed or shut down mid-stream | Not recorded | The entry is written when the stream ends, by the process that streams it. A `:kill`, or a shutdown it does not trap (a node stopped during a deploy, for example), ends that process before it can write. A browser that goes away, a limit or a raised error is recorded. |
| The analytics download (`/editor/analytics/export.json` and `.csv`) | Not recorded | It holds daily counts beside the titles of the content they are about: no visitor's data, no content body, and no search terms, which it leaves out because they can hold personal data. At most it names an item that has since been unpublished, by a title its editors can already see. |
| The redirects download (`/editor/redirects/export.csv`) | Not recorded | A redirect is served to anyone who asks for the old address. The file holds paths, locales and target slugs, no content and no personal data; at most it holds the slug of a target that is a draft or in the trash. |
| The field definitions download (`/editor/fields/export.json`) | Not recorded | It is the site's schema (names, types and settings of its custom fields), with no field's value and no personal data. Importing one in the console is recorded (`org_setting_changed`); `mix kiln.fields.import` is not. |
| A person's export of their own account | Not recorded | It is their own data, asked for in their own session, which has its own sign-in event. |
| The step log of a backup, downloaded from **Backups** | Not recorded | It is what the backup did, already on the page for platform admins, and none of what was backed up. Downloading a backup's file is recorded (`backup_downloaded`, in the [instance log](#the-instance-log)). |
| Files written by a `mix kiln.*` export task on the server | Not recorded | Whoever can run one has the server and its database, and no request or signed-in person to name. |
| Unknown host | Not recorded | No site to attribute it to; the event is skipped. |
| A save of the admin allowlist refused because it would lock you out | Not recorded | Nothing changed. |
| A save of the two-step sign-in requirement refused for a missing or wrong second factor, or `second_factor_requirement_off/1` on a site that requires nothing | Not recorded | Nothing changed. A refusal because the account's second-factor budget ran out records `sign_in_locked` with `scope: "settings"`, as turning two-step sign-in off does. |
| The admin allowlist kill switch (`KILN_ADMIN_ALLOWLIST_DISABLED`) | Not recorded | It is an environment variable read at boot, with no site and no person. The boot log warns while it is set, and your platform's own record of environment changes is the trail. See [admin-allowlist.md](admin-allowlist.md#recovering-from-a-lock-out). |
| Anything that is not a person's write to a settings resource | Not recorded | See above. |
| A person's own write to a tag, category, tag group or content link (the console, a signed-in session) | Not recorded | `api_key_live_write` is there to say which key made a live change; a person's write in the console is their own act, made with a session that has its own sign-in events. |
| An `/mcp` call to a tool the key is not offered (`update_tag` and the other [Live writes](mcp.md#live-writes) tools, from a key without it) | Not in the log | Nothing was written, and a client can repeat the call as often as it likes. It emits the telemetry event `[:kiln_cms, :mcp, :live_write_refused]` instead ([mcp.md](mcp.md#operational-notes)). |

## Privacy: IP addresses, erasure and staging

The log stores the raw IP address and the user agent of each event, and an
email snapshot for known accounts. It does not truncate or hash the address.
They stay until the retention prune or an erasure removes them, so set a window
you can defend (default 365 days, never fewer days than the server's minimum,
90 unless the operator changed it; see
[Minimum retention](#minimum-retention)), and list the table in your
records of processing. [data-flows.md](data-flows.md) has the full inventory.

**Erasure.** When an admin erases a user
(see *Erasure (GDPR Art. 17)* in [data-flows.md](data-flows.md)), the same
transaction runs `KilnCMS.Security.anonymize_actor/1` across every site. For
each event the user acted in, `actor_id`, `actor_label`, `ip` and `user_agent`
are cleared; for each event that names them as its target, `target_id` is
cleared; and `metadata` is emptied on every event touched, because a passkey's
or API key's name can be the person's own words. The event itself, its type and
its time remain, so the log still shows that something happened. The instance
log is scrubbed the same way, in the same sweep. It is
idempotent, and it **fails closed**: a failure in any site (or in the instance
log) is logged, and the erasure then fails and rolls back, so it can be run
again, rather than reporting a partial erasure as done
([When an erasure fails](data-flows.md#when-an-erasure-fails)).

**Staging.** `KilnCMS.Staging.Scrub` (`mix kiln.staging.scrub`, see
[deploy-staging.md](deploy-staging.md)) deletes every row of `security_events`
and `instance_security_events` from a clone of production and reports
`security_events_purged` and `instance_security_events_purged`.

**Not an API.** The log is not on JSON:API, GraphQL or MCP, so there is no
token that can read it. The only reads are the console page and the CSV above,
both admin-gated and scoped to the site you are on. The `kiln_reporting_v1`
SQL views do not include it and are unaffected.

## Watching for failures

An audit write must never break the sign-in or action it reports on, so a
failed write is not shown to the user. It is visible only in the application
log (`security event <type> not recorded: ...`, at `error`) and on two
telemetry events:

| Telemetry event | Meaning |
|---|---|
| `[:kiln_cms, :security, :event_failed]` | An event could not be written. Metadata: `type`. Wire an alert to this one. |
| `[:kiln_cms, :security, :event_sampled_out]` | An event was dropped on purpose: a failed sign-in, an admin allowlist refusal or a refused unlock link over the per-address cap, a blocked address or a rate-limited key already recorded in this window, or a repeat lockout in the same window. Metadata: `type`. A sustained rate of `sign_in_failed` is a guessing attack. Blocked addresses dropped by the in-memory gates before that cap are not counted here; `kiln_cms.ip_block.refused.count` counts every refusal. |

Security alerts have a telemetry event of their own,
`[:kiln_cms, :security, :alert_failed]`; see
[Security alerts](security-alerts.md#for-operators).

Events written inside a transaction (credentials, roles, API keys, settings)
are different: if the event cannot be written, the change rolls back and the
person sees the usual error, so a credential change is never unrecorded.

## For developers

- Domain: `KilnCMS.Security` (an Ash domain; an overlay that restates
  `:ash_domains` must add it, see [overlay-contract.md](overlay-contract.md)).
  Resource: `KilnCMS.Security.Event`. Settings: `KilnCMS.CMS.SiteSecurityLog`.
- Add an emit site to an Ash action with one line:
  `change {KilnCMS.Security.Changes.Record, type: :passkey_added, target: fn record, _cs -> {"user", record.user_id} end, metadata: fn record, _cs -> %{"name" => record.name} end}`.
  Options (`:mode`, `:user`, `:target`, `:metadata`, `:when`, `:tenant`) are in
  the module's docs. Pass the request context into the action with
  `context: socket.assigns.security_context` (LiveView) or
  `KilnCMS.Security.AuthEvents.context(conn)` (controllers). Without it the event
  is still written but has no IP address or user agent.
- A new event type needs an entry in `KilnCMS.Security.Event` (`@types`, and its
  `metadata` keys), a label in `KilnCMSWeb.SecurityLog.type_label/1`, and a row
  in the matrix above.
- `type` is a `KilnCMS.Types.KnownAtom` column (#2509). A type this release
  does not know (one a newer release recorded, read during a rolling deploy or
  after a rollback) loads as `%KilnCMS.Types.UnknownAtom{value: "the_type"}`
  instead of failing the read. So code that reads `event.type` gets either one
  of `Event.types/0` or that struct: match the known atoms and let the struct
  fall through to a catch-all. `Event.metadata_keys/1` returns `[]` for it, and
  `KilnCMSWeb.SecurityLog.type_label/1` labels it "Unrecognized event (name)".
  Writes stay strict: `KilnCMS.Security.record/2` refuses a type outside
  `@types`, and an `UnknownAtom` too. Adding a type is safe for an older release only if
  that release already has this column as `KnownAtom`; see
  [New values in an atom column](releasing.md#new-values-in-an-atom-column).
- An event about the installation rather than a site goes to the instance log:
  add `scope: :instance` to the `Changes.Record` change (or to
  `Recorder.record/2` / `record_after_commit/2`), and put the type in
  `KilnCMS.Security.InstanceEvent` (`@types`, `metadata` keys) instead of
  `Event`. No tenant is resolved for it. A scope other than `:site` or
  `:instance` raises when the action runs (never a silent skip), and `record_sampled/2` refuses
  `:instance`. Reads go through `KilnCMS.Security.list_instance_events/1`;
  retention is `KilnCMS.Security.prune_instance/1` and
  `instance_retention_days/0`.
- Authorization: reads are org-admin only (the instance log's, platform-admin
  only). The recorder, the erasure sweep and
  the prune run as `KilnCMS.Security.system/0`. See
  *Security audit log* in [policy-matrix.md](policy-matrix.md).

## Troubleshooting

| You see | Meaning |
|---|---|
| The **Security log** entry is missing from the sidebar | You are not an admin on this site. |
| A canceled backup is not in the site's **Security log** | It is in the [instance log](#the-instance-log) (#2541), which only platform admins can read. |
| "Only platform administrators can view the instance security log." | Your platform admin role ended just as you filtered or loaded more. Normally the page closes by itself when the role ends. |
| "You don't have permission to view or change this site's security log." | Your role was lowered while the page was open. Reload. |
| "The log could not be loaded." | The read failed; try again, and check the application log. |
| "No member of this site has that email address." | The **Who** filter matched no actor label in this site's log. Check the spelling, or that the person has an event on this site. |
| An expected event is missing | Check the "Not recorded" table; then the sampling cap for failed sign-ins; then `[:kiln_cms, :security, :event_failed]` and the log. |
| "Unrecognized event (some_name)" in a gray badge | A newer release recorded this event, and the release now running does not know the type: usually during a rolling deploy, or after rolling back. The row is kept and shown, the CSV carries the raw name in `type`, the erasure sweep scrubs it and the prune deletes it on schedule. The **Event** filter lists only the types this release knows, so filtering by one hides these rows. They read normally again once every node runs the newer release. |
| `413` on the CSV | More rows match than the export cap. Narrow the date range. |
| Old events are still there | The prune runs once a day, and `KILN_SECURITY_LOG_PRUNE_CRON=false` turns it off; or retention is 0; or the site's saved window is below the server's minimum, which the prune keeps instead (the page says so under **Retention**). |
| "Enter 0, or a whole number of days from 90 to 36500." | The value is below the server's minimum (`KILN_SECURITY_LOG_MIN_RETENTION_DAYS`), above 36500 or not a whole number. Only the operator can lower the minimum. |
| "The retention window could not be saved." | The save failed, or the notice that a shorter window sends could not be written, so nothing changed. Try again, and check the application log. |
