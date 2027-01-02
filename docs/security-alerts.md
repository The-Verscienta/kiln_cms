# Security alerts

The [security log](security-events.md) records what happened. Security alerts
tell someone while it still matters: a new admin, a lockout, two-factor turned
off, a changed single sign-on provider, a stolen API key used again, a blocked
address knocking, an API key over a rate limit (#2245), failed sign-ins
across many accounts.
Each alert arrives as a bell notification and an email, and a site can also
send its alerts to a webhook.

Alerts are built on the security log. Nothing records an alert on its own: an
event is written to the log, and if it is one of the kinds below it raises an
alert in the same database transaction. An event that rolls back raises
nothing. Why alerts are built this way, who hears them and why turning them
down always sends a notice are argued in
[ADR 0027](decisions/0027-security-alerts-derive-from-the-audit-log-and-turning-a-sites-alerts-down-is-never-silent.md).

## What raises an alert

There are two channels. A **site** alert is about one site and goes to that
site's own admins, who can turn each kind off. A **platform** alert is about
the whole installation and goes to every platform admin. Nobody can mute a
platform alert, and only two platform kinds, `api_key_rate_limited` and
`sign_in_velocity`, can be turned off, by a platform admin, which sends
every platform admin a notice
([Turn off rate-limit alerts for API keys](#turn-off-rate-limit-alerts-for-api-keys),
[Turn off alerts for failed sign-ins across many accounts](#turn-off-alerts-for-failed-sign-ins-across-many-accounts)).

Site alerts (each one can be turned off on the site's
[Security alerts](#choose-which-alerts-your-site-sends) page):

| Kind | Label on the page | Raised when | On by default |
|---|---|---|---|
| `new_admin` | New admin | Someone becomes an admin of the site: a membership created or raised to admin (by a platform admin on Team, or by accepting an invitation), a temporary admin grant on the membership, or a registration approved as admin | Yes |
| `role_elevation` | Role raised | A member's role is raised below admin (viewer to editor), or a member is given a temporary role below admin | Yes |
| `failed_sign_ins` | Failed sign-ins | The site reaches **10 failed sign-ins in one 15-minute window** (see [Failed sign-ins](#failed-sign-ins-are-counted-per-site)) | **No** |
| `lockout` | Account locked out | A sign-in throttle locks an account or an address out: too many wrong passwords or second-factor codes | Yes |
| `two_factor_disabled` | Second factor removed | A second factor is removed from an account: the authenticator app turned off, or a passkey removed, by the owner or a platform admin; or a platform admin [resets someone's two-step sign-in](account-administration.md#reset-two-step-sign-in-for-someone-else) (#2536), whose alert reads "An administrator reset someone's two-step sign-in", or whoever runs the server resets it with `KilnCMS.Release.reset_second_factor/2` (#3844), whose alert reads "Someone's two-step sign-in was reset on the server" | Yes |
| `sso_config_changed` | Single sign-on changed | The site's identity provider or a single sign-on domain is saved, verified or removed | Yes |
| `blocked_ip` | Requests from blocked addresses | A request or socket connect from an address on the site's [block list](ip-blocking.md) is refused by a rule an admin added (see [Blocked addresses](#blocked-addresses-raise-one-alert-per-window)). A temporary rule the scanner guard added raises nothing | Yes |
| `form_held_wrong_host` | Form entries held for another host | A form's first entry is held in Spam because its human-verification check was completed on a host the form doesn't accept (#2503), one this deployment does not serve or, with the [site's own keys](human-verification.md#which-hostnames-count), one the site does not: almost always a headless site missing from `CHALLENGE_HOSTNAMES`. Once per form, not per entry; the alert names the form, and its email names the fix (see [Review held submissions](human-verification.md#review-held-submissions)). Another form's first hold in the same 15-minute window is only counted in that window's summary: the security log's `form_entry_held_wrong_host` events name every form. A form held while the kind was off does not alert when it is turned back on. If the alert can't be claimed (a database error), the event isn't kept either, and the form's next such hold tries again (#4097) | Yes |
| `form_check_unusable` | Human verification can't be used | A submission to a form that asks for a check finds that the [site's own human-verification settings](human-verification.md#a-sites-own-keys) can't be used (#4017): the saved secret key can't be decrypted, the provider refuses it, or the provider is no longer available. The entry is held in Spam, or refused when it carries a file. Once per site since those settings were last saved with a change, not per form or entry. The alert names the form it was noticed on, but every form on the site that asks for a check is affected; its email gives the cause and the fix (see [Get your forms working again after the alert](human-verification.md#get-your-forms-working-again-after-the-alert)). A second one in the same 15-minute window, for example after a save that didn't fix it, comes in that window's summary, whose email says the settings were saved again and still couldn't be used: the security log has each `form_check_unusable` event with its reason. An event recorded while the kind was off does not alert when it is turned back on | Yes |
| `registration_pending` | Registration waiting | Someone whose registration waits for [approval](account-administration.md#approving-registrations) on the site confirms their address, or the site's own single sign-on queues an account, new or not (whose address the provider verified). Not a sign-up alone: anyone can sign up with an address they don't own. **Sent by webhook only**: the site's standing admins already get the registration notice in the bell and by email, so this alert adds no bell row and no email (#2515) | Yes |

Platform alerts:

| Kind | Raised when | Can be turned off |
|---|---|---|
| `new_admin` | An account's own role is set or raised to admin (a platform admin), standing or by a temporary grant. This includes each admin seat `mix kiln.beta.round` creates, or adopts from a lower role ([beta-testing.md](beta-testing.md)), and a new `ADMIN_EMAIL` account `priv/repo/seeds.exs` adds to an instance that already has an admin (#3320) | No |
| `platform_role_changed` | A platform admin's admin role is taken away: lowered, or a temporary admin grant ended early or replaced by a lower one | No |
| `new_api_key` | An API key is minted. Rotating a key into its successor is not an alert | No |
| `api_key_abuse` | A rotated-away API key is presented to `POST /api/keys/rotate` again more than 120 seconds after its rotation: two parties held the key, and Kiln revoked the whole chain ([self-rotation](headless-consumer-guide.md#keeping-the-key-alive-self-rotation)) | No |
| `api_key_rate_limited` | A verified API key goes over a rate limit (see [API keys over a rate limit](#api-keys-over-a-rate-limit)) | Yes, by a platform admin. On by default |
| `backup_host_key_changed` | An SFTP backup destination's server presented a host key other than the one a platform admin trusted, so the destination failed (#2222). Names the destination and links to the instance security log. At most once an hour per destination. Each destination has an alert window of its own (#3201), so a second server whose key changes in the same 15-minute window raises its own alert, naming it. Its event is in the instance security log (`backup_destination_host_key_mismatch`); see [backups.md](backups.md#when-the-servers-host-key-changes) | No |
| `sign_in_velocity` | Failed password sign-ins across the whole installation pass a threshold in one 15-minute window: 50 different email addresses with a failure none of them has resolved by signing in, or 500 failures in all (see [Failed sign-ins across many accounts](#failed-sign-ins-across-many-accounts)). Links to the instance security log, where its event is (`sign_in_velocity_exceeded`). Its email says so when the crossing also asks browser sign-ins for the human-verification check installation-wide. At most once an hour | Yes, by a platform admin. On by default |

### What does not raise an alert

- **A platform role raised short of admin.** It is no site's business, and
  the platform kinds have no role elevation of their own.
- **An invitee taking over an unconfirmed account.** Accepting an invitation
  over an account someone registered but never confirmed removes that first
  registrant's second factor (#2453). It is recorded in the security log as
  `second_factor_removed` (and `passkey_removed`) with `via` `invitation`, but
  it is not the owner turning their protection off, so it raises no
  `two_factor_disabled`.
- **A legacy account keeping its tier.** When an account from before
  multi-site memberships gets its first membership, its standing role is
  copied onto it (`via` `legacy_carry`). It gains nothing, so it is not a new
  admin.
- **Erasing a site admin.** Erasure writes no role event, so it raises
  nothing.
- **An admin created outside the role actions.** The first admin made at
  `/setup` or by `priv/repo/seeds.exs` on a fresh database, and the staging
  admin a scrub creates, write no role event, so they raise nothing
  ([Not recorded, and why](security-events.md#not-recorded-and-why) says why for each). A beta-round
  seat is not among them: since 1.13 its tier goes through the same action as
  the **Accounts** page.
- **An automatic address block, or the requests it refuses.** The scanner
  guard adding a temporary rule is recorded as `ip_auto_blocked` and raises
  nothing. The requests that rule then refuses are written to the security
  log as `ip_block_refused` and raise nothing either: they are the rule doing
  its job, and the guard already recorded the block. See
  [Blocked addresses](#blocked-addresses-raise-one-alert-per-window).
- **Human verification that fails for a reason other than the site's own
  settings.** A provider that is down, a server that couldn't run the check,
  settings that couldn't be read, or keys changed while a check was running
  raise no `form_check_unusable`, and neither do the operator's own keys. A
  wrong reCAPTCHA secret key raises nothing either, because Google answers it
  like a bad token. See
  [What does not send the alert](human-verification.md#what-does-not-send-the-alert).
- **A site's unusable human-verification settings, before anyone sends a
  form.** `form_check_unusable` needs a submission.
  [Security posture](security-posture.md#site-human-verification)
  shows a missing provider or an unreadable secret key without one (#4097).
- **Every other security event**: sign-ins (whichever second factor they
  passed), invitations (`member_invited`, `invitation_revoked`,
  `invitation_accepted`; an accept that raises a member's tier also records
  `role_granted`, which can raise **Role raised** or **New admin**), a
  platform admin lifting someone's sign-in pause (`sign_in_pause_lifted`),
  passkeys, recovery codes, API key revocations, an API key refused outside
  its own networks (`api_key_network_refused`), the admin allowlist, other
  site settings, a subscription socket closed because its sign-in ended
  (`socket_session_ended`), a webhook signing secret rotated
  (`webhook_secret_rotated`; an endpoint subscribed to `security.*` events
  also raises a silencing notice), and a platform admin approving an account
  held after a restore (`restore_hold_approved`, in the instance log). They
  stay in the log.

## Who hears about it

| | Bell | Email | Webhook |
|---|---|---|---|
| Site alert | Each **member admin** of the site (the platform admins when it has none), unless the site switched admin notifications off | The same people, except those who muted the email | The site's endpoints subscribed to `security.<kind>` |
| Platform alert | Every platform admin, in the **default site's** bell; other sites' consoles show only how many are unread | Every platform admin; no mute applies | None in this release |
| Silencing notice | Each member admin of the site (the platform admins when it has none) | The same people; no setting or mute applies | The site's endpoints subscribed to `security.alerts_silenced` |
| [Platform notice](#platform-notices) | Every platform admin, the one who acted included, in the **default site's** bell, counted like a platform alert in other sites' consoles | Every platform admin; no setting or mute applies | None |

A **member admin** is an account with an active membership on the site whose
role there is admin, standing or by a live temporary grant, that is not a
platform admin, has not been erased, and is not
[held after a database restore](account-administration.md#approve-accounts-held-after-a-restore).
Editors, viewers, admins of other sites and anonymous visitors never get an
alert. One site kind skips the bell and email columns: `registration_pending`
goes only to the site's subscribed endpoints, whatever the delivery setting,
because the site's standing admins already get the
[registration notice](account-administration.md#get-told-when-someone-is-waiting)
by bell and email. The posture check counts it as reaching someone when an
endpoint subscribes to it or that notice has a recipient
([Security alerts](security-posture.md#security-alerts) on the posture
page). A held platform admin gets no platform alerts or notices either, until
it is approved: a held account can't sign in to act on one, and the restore
may have brought back an admin whose access was removed after the backup. So
a site whose own admins are all held sends its alerts to the platform admins.

Platform admins get platform alerts, not site alerts, even on a site where
they also hold an admin membership: on an installation with many sites they
would otherwise hear about every site's lockouts.

**A site with no member admins sends its alerts and notices to the platform
admins.** On a single-site installation the operator is often a platform admin
with no membership on the site; they are then the only admins the site has, so
its site alerts and silencing notices go to them, in that site's bell, and its
alert email follows their **Your settings** mute like a member admin's. The
Security alerts page says so: "This site has no admins of its own." As soon as
the site has a member admin, alerts go to its member admins only.

A platform alert's bell row lives in the default site, because the bell is per
site. A platform admin sees it in the bell and inbox while working in the
default site's console. In any other site's console, the bell and the inbox
show one entry instead, "3 unread platform alerts", with the line "Open them
in the default site's console". The entry links to the default site's unread
inbox, on that site's console host, where the alerts can be read and marked
read. The count is included in the bell's badge. It counts the backup
notices too ("A backup failed", "A backup reached only some destinations",
#2229), which live in the default site for the same reason
([Reports and alerts](backups.md#reports-and-alerts-2229)).

The entry is a number and nothing else: no site name, headline or address,
and no way to open or mark an alert from there. Another site's console is
that site's origin, where its own admin may be able to run script when no
console host is set (threat model residual risk 16, decision record 0011),
and platform alerts are about every site. The count is worked out from your
account as it is now, so a platform admin demoted while the page is open
sees no count at the next refresh, and an admin of the site who is not a
platform admin never sees one. Platform alerts raised before this release
are not counted: they are only in the default site's bell.

## How an alert arrives

- **Within about a minute.** The alert is claimed when the event is written,
  and a job that runs every minute delivers it.
- **The bell.** Headline "Security alert" (or "Security alerts were turned
  down" for a notice), titled with the site's name. It
  links to **Security log** (`/editor/security-log`); a notice links to
  **Security alerts** (`/editor/security-alerts`). The platform notice that
  everyone was signed out on every site is headed "Everyone was signed out
  on every site" and links to the instance security log
  (`/editor/instance-security-log`) instead.
- **The inbox** (`/editor/inbox`) shows the same row with a one-line
  description such as "An account was locked out (from 203.0.113.0/24)", in
  the language of the console you read it in. A row written before this
  wording was translated shows its English line.
- **The email.** Subject "Security alert on (site): (what happened)", or
  "Security alert summary for (site)" for a summary, "Security alerts on
  (site) were changed" for a notice, and "Platform security alerts were
  changed" or "Everyone was signed out on every site" for a
  [platform notice](#platform-notices).
  It says
  when (UTC), links to the security log on the site's own console host (a
  notice links to the Security alerts page), and says why you got it. Emails
  are in English, whatever language the console is in: an account stores no
  preferred language, and one admin can hold sites in several
  ([ADR 0029](decisions/0029-security-alert-email-stays-english-until-accounts-store-a-locale.md)). They go through the
  installation's own mail relay, never a site's (see
  [For operators](#for-operators)).
- **Never a name or address of a person.** Neither the bell, the email nor the
  webhook carries an email address, a user agent, a secret or a webhook URL
  (a webhook URL is treated as a credential:
  [ADR 0028](decisions/0028-webhook-urls-are-credentials-masked-wherever-they-are-shown-exported-or-logged.md)).
  The client's IP address is shown only as its network unless the site opted
  in (see [IP addresses in alerts](#ip-addresses-in-alerts)).

### One alert per kind every 15 minutes

Alerts are grouped into 15-minute windows aligned to the database clock (on
the quarter hour, UTC). The first event of a kind in a window raises the
alert. Later events of the same kind in the same window raise nothing more on
their own; about a minute after the window closes, a **summary** says how many
there were ("A new administrator: 4 in this alert window"). The summary is sent
only when there was more than the alert already said: more than one event,
or for failed sign-ins more than the count the alert carried (see below).

Windows are per site for site alerts, and one for the whole installation for
platform alerts, except `backup_host_key_changed`, which has one per backup
destination (#3201), and `sign_in_velocity`, whose window is an hour. Each kind has its own window, so an API key going over a rate
limit never uses up the window a stolen key's `api_key_abuse` alert is sent
in. Silencing notices are never grouped: each one is sent.

### Failed sign-ins are counted per site

When `failed_sign_ins` is on, every failed sign-in on the site is counted:
a wrong password, a wrong second-factor code, a sign-in refused by
[human verification](human-verification.md). An administrator's correct
password refused because it is in a known breach is not counted
([Check administrator passwords at sign-in](account-administration.md#check-administrator-passwords-at-sign-in)):
it is not a guess. The count is per site, not per
address or account, which an attacker chooses: 40 attempts from 40 addresses
count the same as 40 from one.

The failed sign-in that takes the window's count to 10 raises the alert,
which names that attempt's address. The window's total arrives in the
summary. Because the windows are fixed, 10 failures that straddle a quarter
hour can stay under the threshold in both windows.

The alert's count can be more than 10. The site's count is kept in several
rows, so that a burst of failed sign-ins does not queue on one database row,
and attempts that arrive together each add to their own row before any of
them reads the total. The first of them to see 10 or more raises the alert,
and the count it saw (11, say) is the one the alert carries. A summary
follows only when the window's total ends above that count. Still only one
alert is sent per window, however many servers see the threshold crossed.

If the database cannot be reached, each server counts failed sign-ins on
its own until it can, and raises the alert when its own count reaches 10.

A site with the kind off counts nothing. Turning it on takes effect at once on
every node.

The [security log samples failed sign-ins](security-events.md#failed-sign-ins-refusals-and-rate-limited-keys-are-sampled-lockouts-are-not)
(5 per address per 15 minutes). The attempt that crosses the threshold (on
each server, the first one there to see it) is written to the log even past
that cap, so the alert always has its event.

### Blocked addresses raise one alert per window

When `blocked_ip` is on (the default), a request refused by the site's
[block list](ip-blocking.md) raises an alert: an HTTP request (the empty
`403`), a page's LiveView connection, or a connect to `/ws/gql`,
`/ws/collab` or `/ws/bridge`.

**Rules the scanner guard added don't alert.** The temporary rules the
[scanner guard](ip-blocking.md#block-scanners-automatically) adds are rules
like any other for blocking, but the requests they refuse raise no
`blocked_ip` alert and are left out of the summary. They are still written to
the security log as `ip_block_refused`, with `source` `scanner_guard`. Each
rule records who added it when it is created, and nobody can set or change
that: a rule an admin adds on **Blocked addresses** is the admin's, whatever
its note or expiry. When an admin's rule and an automatic one both contain the
address, the admin's rule is the one that matched, and it alerts. Automatic
rules created before the upgrade to this release count as an admin's and keep
alerting until they expire (for operators: see
[Running more than one server](#running-more-than-one-server)).

A blocked address is a flood by nature, so it is thinned out in memory
before anything reaches the database:

- Each server lets through the first refusal of each client network per
  site per 15-minute window, and at most **20 networks per site per window**
  for admins' rules, and another 20 for the scanner guard's. The two are
  counted apart, so a flood the scanner guard is already refusing cannot use
  up the samples an admin's rule gets. A client network is an IPv4 address,
  or an IPv6 address's `/64`.
- What gets through is written to the security log as `ip_block_refused`,
  once per site and network per window across all servers. The event names
  the **rule that matched and the surface** (`http`, `live`, `gql`,
  `collab`, `bridge`), and has **no IP address and no user agent**: nothing
  records a blocked address.
- The first event of the window raises the alert: "A blocked address was
  refused (rule 203.0.113.0/24)". The rule is masked like an address (see
  [IP addresses in alerts](#ip-addresses-in-alerts)).
- The summary counts the client networks recorded in the window, at most 20
  per server ([Running more than one server](#running-more-than-one-server)),
  not the requests refused. For the number of refusals, see the
  `kiln_cms.ip_block.refused.count` counter
  ([Observability](observability.md#blocked-addresses)).

**How many to expect.** A blocked client that keeps trying raises one alert
every 15 minutes, 96 a day for each admin, by bell and by email. When more
than one network is refused in a window, a summary follows each alert, so the
most a site sends is one alert and one summary per window, 192 a day. To
stop them, untick **Requests from blocked addresses** on the Security alerts
page (the [steps](#choose-which-alerts-your-site-sends) below). The refusals are still
written to the security log, sampled the same way, but no alert is sent.

The alert setting is not the **Blocked addresses** page under
**Sign-in & access** (`/editor/ip-blocks`), where the rules themselves are.
Removing a rule there stops the alerts it raises.

### API keys over a rate limit

`api_key_rate_limited` is a platform alert: every platform admin gets it by
bell and email, with no mute, and no webhook carries it. It is raised when an
API key that this server has verified goes over one of these rate limits:

| Limit (`bucket`) | Covers |
|---|---|
| `api` | JSON:API and the REST routes under `/api`, the change feed (`/api/feed`), MCP (`/mcp`, including a batch over its message budget) and the ActivityPub inbox (`POST /actor/inbox`) |
| `gql` | `/gql`, including a batch over its operation budget |
| `media_upload` | Uploads and imports under `/api/media` |
| `media_transform` | Image transforms, `/media/:id/t/...` |
| `plugin_endpoint` | Plugin routes |
| `media_render` | Image transforms that have to render a new derivative (a cache miss on `/media/:id/t/...`), 120 a minute by default (#2809) |
| `preview_api` | Headless reads that present a preview token: `/api/json`, `GET /api/content/:type/:slug` and `GET /api/visual-editing/:type/:slug` (#2809) |
| `unlock` | Passphrase attempts against locked content: `POST /api/content/:type/:slug/unlock` and the lock page's `POST /_unlock` (#2809) |
| `feed_join` | Connects to the change feed, `GET /api/feed`. A refusal here is still the stream's `200` with `event: busy`, never a `429` (#2809) |

No other limit raises it. Sign-in, forms, page delivery and the rest are
about addresses, not keys. The limit on the API explorer and the schema
downloads (`docs`) is left out on purpose (an owner decision on #2809), so a
key over it raises nothing.

**"Verified" means used successfully on this server recently.**
A rate limit refuses a request before the key in it is checked, and checking
it there would cost a database read on every refused request. So each server
remembers, in memory, the keys that authenticated on it, as a SHA-256 of the
key and the key's id. An entry lasts 5 minutes from when it was written, and
a successful request rewrites it only once it is more than 2.5 minutes old (so
an authenticated request costs one hash and one memory read, not a write). A
key in steady use therefore stays remembered, and is forgotten between 2.5 and
5 minutes after its last successful request on that server. A refused
request whose key is not remembered (forged, unknown, revoked, expired, never used on this
server, or a JWT from the headless sign-in rather than a key) is counted on the
`kiln_cms.security.api_key_trip.count` counter and nothing else. Why the key
is not checked at the refusal, and why servers do not share what they
remember, is argued in [ADR 0053](decisions/0053-rate-limit-alerts-trust-a-node-local-verified-key-cache-never-a-check-on-the-refusal-path.md). That means:

- On image transforms (`media_transform` and `media_render`), plugin routes,
  the lock page's `POST /_unlock` and the change feed's connect budget
  (`feed_join`, charged before the feed checks a key), a refusal alerts only
  if the same key was used on an authenticated API on the same server
  recently enough to still be remembered (2.5 to 5 minutes, as above). Behind
  a load balancer, the earlier use and the refusal have to land on the same
  server (see
  [Running more than one server](#running-more-than-one-server)).
- `preview_api` and `POST /api/content/:type/:slug/unlock` are charged after
  the `/api` pipeline has checked the key, so the key there is always
  verified. A forged or revoked key never reaches them: it is answered `401`
  first, and records nothing.
- `/ws/gql` cannot carry an API key (the socket accepts only a JWT), so a
  refusal there never alerts.
- A key revoked while it is still remembered records nothing: the key is
  reloaded before the event is written, and must still be valid.

**One per key and limit per window.** Each server notes a key once per limit
per 15-minute window. The security log gets one `api_key_rate_limited` event
per key and limit per window across servers, and the platform gets one
alert, then a summary counting the key-and-limit pairs. The window is the
kind's own, so it never delays a stolen-key `api_key_abuse` alert.

**Where it is logged.** In the security log of the key owner's site when the
owner has exactly one active membership, otherwise the default site's; the
host the request named never decides. The event has no person (whoever
presented the key is not known to be its owner); its target is the key, its
`metadata` the key's `name` and the `bucket`, and its IP address the
request's. The alert shows the address as its network only, like every
platform alert: "An API key hit a rate limit (from 203.0.113.0/24)".

**False positives.** The limits are per client address, not per key. A
legitimate key behind a NAT or proxy that someone else is flooding is refused
too, and alerts. If that is routine for your installation (clients that batch
heavily, shared egress), a platform admin can
[turn this alert off](#turn-off-rate-limit-alerts-for-api-keys).

### Failed sign-ins across many accounts

`sign_in_velocity` is a platform alert about the whole installation. Kiln
counts failed password sign-ins (a wrong password, or an email address with
no account) across every site and both sign-in doors, `/sign-in` and
`POST /api/auth/sign_in`. A failure is resolved when the same email address
then signs in. The alert is raised when, in one 15-minute window, the
installation has 50 different email addresses with an unresolved failure,
or 500 failures in all. How the count works, and what it does on the
sign-in page, is in
[human-verification.md](human-verification.md#failed-sign-ins-across-many-accounts).

- **What it says.** The bell row and the email read "Failed sign-ins on many
  accounts across the installation"; the email's subject is "Security alert
  on (site name): Failed sign-ins on many accounts across the installation",
  naming the default site. The link opens the instance security log. The
  alert carries one figure, the count that crossed its threshold
  (unresolved addresses, or failures). It names no address, network or
  account. When the crossing also puts browser sign-ins behind the
  human-verification check (the event's `installation_challenge` is `true`),
  the email adds: "Until failed sign-ins stay below the thresholds for a
  whole counting window, sign-ins in the browser are asked to prove they're
  human. Set KILN_SIGN_IN_INSTANCE_CHALLENGE=false to keep the alert without
  the check."
- **What else happens.** With a usable provider, the same crossing turns on
  the [installation-wide check](human-verification.md#installation-wide-pressure):
  every password sign-in on `/sign-in` needs the check, except from a
  browser that has signed in to that account before, until the installation
  has been below both thresholds for a whole window. The alert and the
  check are separate switches: turning the alert off below leaves the check
  on, and `KILN_SIGN_IN_INSTANCE_CHALLENGE=false` turns the check off and
  leaves the alert.
- **How often.** At most one alert an hour for the whole installation,
  whichever node counts the crossing. It has no summary.
- **The event.** Each crossing is recorded in the
  [instance security log](security-events.md#the-instance-log) as
  **Failed sign-ins across many accounts** (`sign_in_velocity_exceeded`), at
  most once per 15-minute window, whether or not the alert is on.
- **Who gets it.** Every platform admin, like the other platform alerts. No
  webhook carries it.

An installation that serves many people can cross these thresholds in
normal use; that is why a platform admin can turn it off. The thresholds
are in Elixir config
([Change the failed sign-in thresholds](human-verification.md#change-the-failed-sign-in-thresholds)).

## Choose which alerts your site sends

You need the admin role on the site (a platform admin has it on every site).
Editors and viewers do not see the page and are refused if they open its
address.

1. Open **Security alerts** under **Organization** in the console sidebar,
   or go to `/editor/security-alerts`. You see three parts: **Alerts**,
   **Delivery** and **Not set here**. A platform admin also sees **Platform
   alerts** (see
   [Turn off rate-limit alerts for API keys](#turn-off-rate-limit-alerts-for-api-keys)).
2. Under **Alerts**, tick the kinds you want and untick the ones you don't.
   Each has a line saying what raises it. **Failed sign-ins** reads "10 failed
   sign-ins in 15 minutes on this site. Off by default." **Requests from
   blocked addresses** reads "A request from an address on this site's block
   list is refused. Temporary rules the scanner guard adds don't raise it. One
   alert every 15 minutes, then a summary. On by default. Your block list is
   under Sign-in & access → Blocked addresses."
3. Under **Delivery**:
   - **Notify this site's admins by bell and email**: untick it and the site's
     admins get no bell row and no email for site alerts. Webhooks subscribed
     to security events still receive them.
   - **Show the full IP address in alerts**: tick it to show the whole
     address instead of its network. A warning appears under it: full
     addresses are personal data, copied into every admin's inbox and every
     subscribed webhook, out of reach of the site's retention setting.
4. Select **Save**. You see "Security alert settings saved." If the save
   turned an alert off or switched off admin notifications, it says "Security
   alert settings saved. Every admin of this site has been sent a notice."
   (see [Silencing notices](#silencing-notices)).

The banner above the form says the same before you save: "Turning an alert off
or switching off admin notifications sends every admin of this site a notice.
That notice can't be turned off or muted."

Platform alerts are not site settings. The **Not set here** section lists them
and links to **Webhooks**, where an endpoint can subscribe to the site's
alerts (see [Send alerts to a webhook](#send-alerts-to-a-webhook)).

Saving the page is itself recorded in the security log, as
`org_setting_changed` with `setting` `site_security_alerts`.

## Turn off rate-limit alerts for API keys

`api_key_rate_limited` is one of the two platform alerts that can be turned
off (the other is
[`sign_in_velocity`](#turn-off-alerts-for-failed-sign-ins-across-many-accounts)). It
starts on. Only a platform admin can change it, and the change applies to
the whole installation, not one site.

1. Open **Security alerts** (`/editor/security-alerts`) on any site. Below
   the site's form you see **Platform alerts**, with the line "Shown to
   platform admins only. These go to every platform admin, for the whole
   installation. Turning one off is recorded in the instance security log,
   and every platform admin is sent a notice." Its **Learn more** link
   opens this section of the guide in a new tab.
   Site admins who are not platform admins don't see this part.
2. Untick **API keys over a rate limit**. The line under it reads "A verified
   API key goes over a rate limit. One alert every 15 minutes, then a
   summary, to every platform admin." The **?** at the end of that line
   ("About when a rate-limit alert is raised") opens **When an alert is
   raised**: "Some refusals raise no alert, especially when Kiln runs on more
   than one server: an alert is raised only by a server that recently
   verified the key." Its **Learn more** link opens
   [Running more than one server](#running-more-than-one-server).
3. Select **Save platform alerts**. You see "Platform alert settings saved.
   Every platform admin will be sent a notice." Saving with nothing newly
   turned off, or turning it back on, says "Platform alert settings saved."
   and sends nothing. The message follows what the save itself wrote: if
   another platform admin turned the kind off after your page loaded, your
   save sends no second notice and does not promise one.
4. Within about a minute every platform admin, you included, gets the
   **platform notice**: a bell row in the default site's console, headed
   "Security alerts were turned down", whose inbox line reads "Some platform
   security alerts were turned off", and an email, "Platform security alerts
   were changed", saying "Turned off: API keys over a rate limit." (the
   kind named as its checkbox is) with a link to the Security alerts page. In any other site's console it is
   counted in the "unread platform alerts" entry.
5. Open **Security log**, then **Instance log**. The save is there as
   **Platform security alerts changed** (`platform_alerts_changed`), with
   `disabled_kinds` `api_key_rate_limited`, or `none` after turning it back
   on.

From the next delivery on, nothing is sent for the kind. The
`api_key_rate_limited` events are still written to the security log, and the
alert's window is still claimed and stamped delivered; only the bell and
email are skipped.

The platform notice (#2811) is the installation's counterpart of a site's
[silencing notice](#silencing-notices), so a hijacked platform admin session
cannot turn the alert off without every other platform admin hearing of it:

- **Who gets it.** Every platform admin as they are when it is delivered,
  a live temporary platform grant included and erased accounts excluded. The
  one who saved is included too, so a single-admin installation still hears
  about a change it did not make. Site admins who are not platform admins
  never get it.
- **No way to quiet it.** No setting turns it off and no mute applies,
  including the **Security alerts** mute under **Your settings**. It is
  never grouped: each save that turns a kind off sends one. It has no
  summary and no webhook carries it, like the platform alerts.
- **Written with the save, or not at all.** The notice is written in the
  save's own transaction, with the instance log event. If it cannot be
  written, the save fails, nothing changes, and the page says "The platform
  alert settings could not be saved."

What can go wrong:

- **"Only platform administrators can change the platform's security
  alerts."** Your platform admin role ended just as you saved. Nothing
  changed. Normally the page reloads or closes by itself when the role ends.
- **"The platform alert settings could not be saved."** The save failed, for
  example because its instance log event or its platform notice could not be
  written (all three are saved together). Nothing changed; try again and
  check the application log, which says "Platform alert settings not saved:
  the platform notice could not be written: …" when the notice was the
  cause.
- **The alerts keep coming after you turned the kind off.** The setting
  could not be read when an alert was delivered; delivery then treats the
  kind as on and logs "Security alerts: the platform alert settings could
  not be read (…); every platform kind is treated as on."

## Turn off alerts for failed sign-ins across many accounts

`sign_in_velocity` starts on. Only a platform admin can turn it off, for the
whole installation, on the same form as
[rate-limit alerts](#turn-off-rate-limit-alerts-for-api-keys).

1. Open **Security alerts** (`/editor/security-alerts`) on any site. Below
   the site's form you see **Platform alerts**.
2. Untick **Failed sign-ins across many accounts**. The line under it reads
   "Password sign-ins fail on many different accounts across the
   installation. One alert every 60 minutes, to every platform admin."
3. Select **Save platform alerts**. You see "Platform alert settings saved.
   Every platform admin will be sent a notice."
4. Every platform admin gets the platform notice, as for rate-limit alerts;
   its email says "Turned off: Failed sign-ins across many accounts."
5. In the **Instance log**, the save is **Platform security alerts changed**
   (`platform_alerts_changed`), with `disabled_kinds` `sign_in_velocity`
   (with `api_key_rate_limited` too, comma-joined, when both are off).

From then on no alert is raised for the kind: unlike a rate-limit alert, its
window is not claimed at all. The instance log keeps recording
`sign_in_velocity_exceeded`, and `/sign-in` keeps asking for the check on a
network past its threshold, and everywhere while the installation is past
its thresholds (turn that off with `KILN_SIGN_IN_INSTANCE_CHALLENGE=false`).
Tick the box and save to turn it back on.

What can go wrong is the same as for rate-limit alerts, above.

## Mute the alert emails for yourself

Each member admin can stop the emails for site alerts without turning
anything off for the other admins.

1. Open **Your settings** (`/editor/settings`) and go to **Email
   notifications**.
2. Untick **Security alerts — email me about security events on sites I
   administer**. The line under it says what it does not mute.
3. Select **Save preferences**.

The mute is one switch for every site you administer, and it mutes only the
**email** of **site** alerts: the bell row is still written. It does not mute platform alerts, silencing notices or platform notices,
which are always emailed. The switch is shown only to member admins of some site; a platform
admin, whose alerts are the platform's, does not see it. Only the account
holder can change it: a platform admin editing another account's preferences
is refused ("can only be changed by the account holder").

## Silencing notices

Some changes make alerts quieter, and an intruder with an admin's access would
make them first. Each of these sends the site's member admins an
`alerts_silenced` notice by bell and email, and to the site's webhooks
subscribed to `security.alerts_silenced`. No setting turns a notice off and no
mute silences it.

| Change | `change` in the notice | What triggers it |
|---|---|---|
| An alert kind turned off | `kind_disabled` | A save of Security alerts that turns off a kind that was on. The notice lists the kinds. Resetting the settings to their defaults (`CMS.reset_site_security_alerts/1`; the page has no reset button) while **Failed sign-ins** was on counts too. The email and a Slack message name each kind as its checkbox does ("Turned off: Account locked out."); a webhook's `kinds` keeps the kind names (`lockout`) |
| Admin notifications switched off | `admin_notifications_off` | A save that unticks **Notify this site's admins by bell and email** |
| A security webhook changed | `webhook_changed` | Editing an endpoint subscribed to any `security.*` event: its URL changed, **Active** unticked, or a `security.*` event unticked |
| A security webhook deleted | `webhook_removed` | Deleting such an endpoint |
| A security webhook's secret rotated | `webhook_secret_rotated` | **Rotate secret** on such an endpoint. The receiver stops verifying deliveries until it has the new secret |
| A security webhook auto-disabled | `webhook_auto_disabled` | Delivery switching such an endpoint off after repeated failures ([Auto-disable](webhooks.md#auto-disable)). Raised once, by the failure that switched it off: another delivery exhausting against the endpoint at the same moment raises nothing |
| An admin removed | `admin_removed` | Someone removes another person's admin membership from the site |
| An admin demoted | `admin_demoted` | Someone lowers another person's admin role on the site |
| A temporary admin role ended | `admin_grant_revoked` | Someone ends another person's temporary admin grant on the site early, or replaces it with a lower one |
| The site's mail relay changed | `mail_relay_changed` | A person saves or removes the site's own mail relay. Security alert email does not use it, but every other mail of the site does |
| The security log keeps events for less time | `security_log_retention_lowered` | A save of **Keep events for (days)** on **Security log** that shortens the window in force (365 to 90, forever to 400), or a reset of the window to a shorter default, by a person or with no actor. The notice carries `days` and `previous_days`, the windows in force after and before (`0` is forever). The page says "Retention saved. The site's administrators were notified." The email's subject is "The security log on *site* now keeps events for less time"; it gives both windows and links to the site's **Security log**, as the bell row does. See [Set how long events are kept](security-events.md#set-how-long-events-are-kept) |

The admin changes notify only when one person changes another: demoting
yourself, or a change made by the system with nobody behind it, sends no
notice. A shorter security log window notifies whoever made it, the admin who
saved included, and a write with no actor too. Turning a kind back on, switching admin notifications back on,
showing full addresses, subscribing an endpoint to more events and switching
one back on raise nothing.

A notice is written in the same transaction as the change. If the notice
cannot be written, the change is refused and rolls back: alerts are never
turned down without a word
([ADR 0027](decisions/0027-security-alerts-derive-from-the-audit-log-and-turning-a-sites-alerts-down-is-never-silent.md)).

### Platform notices

Some acts are the whole installation's, not one site's, and only a platform
admin can take them. A site notice goes to one site's admins, so these send a
**platform notice** instead: an `alerts_silenced` dispatch on the
`platform_notice` channel, to every platform admin by bell and email. One
site act sends a platform notice as well as its site notice: a shorter
security log window on a site with member admins of its own (a site without
them already sends its site notice to the platform admins).

| Change | `change` in the notice | What triggers it | What it says |
|---|---|---|---|
| A platform alert turned off | `platform_kind_disabled` | A save of **Platform alerts** on **Security alerts** that turns off **API keys over a rate limit** (#2811) or **Failed sign-ins across many accounts**. See [Turn off rate-limit alerts for API keys](#turn-off-rate-limit-alerts-for-api-keys) and [Turn off alerts for failed sign-ins across many accounts](#turn-off-alerts-for-failed-sign-ins-across-many-accounts) | Bell "Security alerts were turned down", inbox line "Some platform security alerts were turned off"; email "Platform security alerts were changed", "Turned off: API keys over a rate limit." (or the kinds turned off, as their checkboxes name them), linking to **Security alerts** |
| Everyone signed out on every site | `all_sessions_revoked_everywhere` | A platform admin used [Sign everyone out on every site](account-administration.md#sign-everyone-out-on-every-site) on **Sessions** (#3487). Sent even when nobody else was signed in | Bell "Everyone was signed out on every site", inbox line "Everyone on every site was signed out"; email "Everyone was signed out on every site", "Signed out 240 sessions on every site.", linking to the instance security log |
| A site's security log keeps events for less time | `site_security_log_retention_lowered` | The site notice `security_log_retention_lowered` above, on a site that has member admins of its own. Written in the same transaction as the save and the site notice, with the `site_id`, `days` and `previous_days`; one that can't be written rolls the save back | Bell "Security log retention was shortened", inbox line "A site's security log now keeps events for less time"; email "The security log on *site* now keeps events for less time", naming the site and both windows. The email and the bell row link to that site's **Security log** on the site's own console, so the bell row opens it with a full page load, or in place when it is read on that same console (#2515) |
| A two-step sign-in reset on the server | `second_factor_reset_from_server` | Whoever runs the server ran [`KilnCMS.Release.reset_second_factor/2`](account-administration.md#reset-a-platform-admins-two-step-sign-in-on-the-server) (#3844), the only way to reset a platform admin's two-step sign-in. Written in the reset's transaction, with the account's `user_id`; one that can't be written rolls the reset back | Bell "A two-step sign-in was reset on the server", inbox line "An account's two-step sign-in was reset on the server"; email "A two-step sign-in was reset on the server", naming the account by address, linking to the instance security log |

The second is not a change to the alerts, but it uses the same kind,
`alerts_silenced`, because it needs the same guarantees: an intruder holding
a platform admin's session could sign every real admin out while keeping
their own session, and nobody would hear of it. Every platform notice follows
the same rules:

- **Who gets it.** Every platform admin as they are when it is delivered, a
  live temporary platform grant included and erased accounts excluded. The
  one who acted is included too: a session taken over is the case it is for,
  the real owner of the account then gets the email, and a single-admin
  installation still hears about a change it did not make. Site admins who
  are not platform admins never get it.
- **No way to quiet it.** No setting turns it off and no mute applies,
  including the **Security alerts** mute under **Your settings**. Each act
  sends its own; none is grouped or summarized, and no webhook carries it.
- **Written with the act, or the act does not happen.** The notice is
  written in the act's own transaction, beside its security log event. If it
  cannot be written, the save fails ("The platform alert settings could not
  be saved.", or for a site's security log window "The retention window
  could not be saved."), or nobody is signed out ("Nobody was signed out:
  the platform admins could not be sent a notice. Try again.").
- **Where it lives.** Its bell row is in the default site's console, like a
  platform alert's, and other sites' consoles count it in their "unread
  platform alerts" entry.

Why a platform notice also covers a platform act every platform admin must
hear of: [ADR 0027](decisions/0027-security-alerts-derive-from-the-audit-log-and-turning-a-sites-alerts-down-is-never-silent.md),
"Amendment (2026-11-28, #3487)"; why a site's shorter security log window
sends one: the same ADR, "Amendment (2026-12-16)".

## IP addresses in alerts

The security log keeps every event's full address. An alert shows less:

- **By default**, an IPv4 address as its `/24` (`203.0.113.7` becomes
  `203.0.113.0/24`) and an IPv6 address as its `/48` (`2001:db8:1:2::7`
  becomes `2001:db8:1::/48`). An IPv4-mapped IPv6 address is shown as IPv4.
- **With Show the full IP address in alerts ticked**, the full address, in the
  bell, the email and the webhook payload of that site's alerts.
- **Platform alerts always show the network only.** No site chose to show
  the address.

A `blocked_ip` alert carries no address at all: its event records none. It
names the block rule that matched, masked by the same setting. By default a
rule narrower than a `/24` (IPv4) or a `/48` (IPv6) is shown as that network,
so a rule for one host does not name the host (`203.0.113.7/32` becomes
`203.0.113.0/24`, `2001:db8:1:2::/64` becomes `2001:db8:1::/48`); a broader
rule, such as `10.0.0.0/16`, is shown as it is. With **Show the full IP
address in alerts** ticked, the rule is shown as stored. The security log
keeps the rule in full.

## Send alerts to a webhook

A webhook endpoint of the site can receive the site's alerts and its silencing
notices, signed like every other delivery. Platform alerts are not sent to any
webhook in this release.

1. Open **Webhooks** (`/editor/webhooks`). You need the admin role on the site.
2. Create an endpoint, or edit one.
3. In the event list, find the **`security`** group and tick the events you
   want: `security.new_admin`, `security.role_elevation`,
   `security.failed_sign_ins`, `security.lockout`,
   `security.two_factor_disabled`, `security.sso_config_changed`,
   `security.blocked_ip`, `security.form_held_wrong_host`,
   `security.form_check_unusable`, `security.registration_pending` and
   `security.alerts_silenced`. **Select all** in
   the group ticks them all. None of them is in the defaults, so an existing
   endpoint receives nothing until you tick them, and an endpoint made before
   `security.blocked_ip`, `security.form_held_wrong_host`,
   `security.form_check_unusable` or `security.registration_pending` existed does not
   receive it until you tick it. The **Select all** above the whole list leaves them
   out, so an endpoint never picks them up by accident.
4. Save. The next alert of a ticked kind is delivered to the endpoint within
   about a minute, and is listed in its delivery history.

A site alert still goes to the site's webhooks when **Notify this site's
admins by bell and email** is off, but not when its kind is off.

Deliveries are retried, count toward [auto-disable](webhooks.md#auto-disable),
and can be redelivered like any other event. Changing, deleting, rotating or
auto-disabling an endpoint subscribed to any `security.*` event sends a
[silencing notice](#silencing-notices).

### Payload

The body is the usual `{"event", "delivery_id", "data"}` envelope, signed with
`x-kilncms-webhook-signature` (see
[Verifying the signature](webhooks.md#verifying-the-signature)). `data` has
one of three shapes, told apart by `phase`.

Every phase carries:

| Key | Value |
|---|---|
| `phase` | `"alert"`, `"summary"` or `"notice"` |
| `kind` | The alert kind (`"lockout"`, …), or `"alerts_silenced"` for a notice |
| `channel` | `"site"` for an alert or summary, `"notice"` for a notice |
| `site_id`, `site_name` | The site the alert is about |
| `occurred_at` | ISO 8601, UTC. The event's time for an alert, the window's end for a summary, the change's time for a notice |
| `console_url` | The site's **Security log** (alert, summary) or **Security alerts** page (notice) on its console host |

An **alert** adds `window` (`started_at`, `ends_at`), `count` (`1`, or for
`failed_sign_ins` the count that crossed the threshold: `10` or more, see
[Failed sign-ins](#failed-sign-ins-are-counted-per-site)) and `event`,
the security log event that raised it:

```jsonc
// POST to your endpoint, security.lockout
{
  "event": "security.lockout",
  "delivery_id": "6f1c…",
  "data": {
    "phase": "alert",
    "kind": "lockout",
    "channel": "site",
    "site_id": "0d6e…",
    "site_name": "Example",
    "occurred_at": "2026-11-10T14:03:12.418204Z",
    "window": { "started_at": "2026-11-10T14:00:00.000000Z", "ends_at": "2026-11-10T14:15:00.000000Z" },
    "count": 1,
    "console_url": "https://example.org/editor/security-log",
    "event": {
      "id": "9a40…",
      "type": "sign_in_locked",
      "actor_id": "c2b7…",
      "target_type": null,
      "target_id": null,
      "ip": "203.0.113.0/24",
      "metadata": { "method": "password", "scope": "account" }
    }
  }
}
```

`event.metadata` holds the event's allowlisted keys, the same as the security
log's ([What is recorded](security-events.md#what-is-recorded)), except that a
block `rule` is masked like an address. `event` is absent when the event was
already removed by the log's retention before the alert was delivered.

A `security.blocked_ip` alert's `event` has `ip` `null` and names the rule and
the surface instead:

```jsonc
// data.event of a security.blocked_ip alert, the site showing networks only
{
  "id": "4c1e…",
  "type": "ip_block_refused",
  "actor_id": null,
  "target_type": null,
  "target_id": null,
  "ip": null,
  "metadata": { "rule": "203.0.113.0/24", "surface": "http" }
}
```

Only a refusal by a rule an admin added is delivered: one by a temporary rule
the scanner guard added raises no alert, so no `security.blocked_ip` delivery
and no summary. The payload of the ones that are delivered is unchanged; the
`source` key the security log gives an automatic rule's refusal never reaches
a webhook.

A `security.form_held_wrong_host` alert's `event` is the form's
`form_entry_held_wrong_host` event: no person and no address, the form as its
target, and the form's id and slug, never the entry's values or the host the
check was solved on:

```jsonc
// data.event of a security.form_held_wrong_host alert
{
  "id": "1b7d…",
  "type": "form_entry_held_wrong_host",
  "actor_id": null,
  "target_type": "form",
  "target_id": "5e02…",
  "ip": null,
  "metadata": { "form_id": "5e02…", "form_slug": "contact" }
}
```

A `security.form_check_unusable` alert's `event` has no person and no address
either. Its target is the form the problem was noticed on, though every form
on the site that asks for a check is affected. `reason` is
`secret_unreadable`, `secret_refused` or `provider_gone`. It never holds a
key, the provider's answer or anything from the submission:

```jsonc
// data.event of a security.form_check_unusable alert
{
  "id": "7c3f…",
  "type": "form_check_unusable",
  "actor_id": null,
  "target_type": "form",
  "target_id": "5e02…",
  "ip": null,
  "metadata": { "reason": "secret_unreadable", "form_id": "5e02…", "form_slug": "contact" }
}
```

A `security.registration_pending` alert's `event` is either
`registration_confirmed` (an applicant waiting on the site confirmed their
address, or put a registration the site's expiry turned away back in the
queue from `/account`, #2515; the applicant is the target, and the metadata
is empty) or
`registration_queued` with `metadata.method` `"site_sso"` (the site's own
single sign-on queued an account, new or not). Neither names the applicant's address:
look them up on **Registrations**.

A **summary** adds `window` and `count` (the window's total) and has no
`event`:

```json
{
  "phase": "summary",
  "kind": "failed_sign_ins",
  "channel": "site",
  "site_id": "0d6e…",
  "site_name": "Example",
  "occurred_at": "2026-11-10T14:15:00.000000Z",
  "window": { "started_at": "2026-11-10T14:00:00.000000Z", "ends_at": "2026-11-10T14:15:00.000000Z" },
  "count": 41,
  "console_url": "https://example.org/editor/security-log"
}
```

A **notice** (`security.alerts_silenced`) adds `change` (one of the values in
[Silencing notices](#silencing-notices)), `kinds` (the kinds turned off, for
`kind_disabled`; otherwise `[]`), `endpoint_id` (for the webhook changes) and
`actor_id` (the person who made the change, or `null`). A
`security_log_retention_lowered` notice also carries `days` and
`previous_days`, the site's security log windows in force after and before
the save (`0` is forever), and its `console_url` is the site's
`/editor/security-log`. Both keys are new; no other notice carries them.

```json
{
  "phase": "notice",
  "kind": "alerts_silenced",
  "channel": "notice",
  "site_id": "0d6e…",
  "site_name": "Example",
  "occurred_at": "2026-11-10T14:20:41.002113Z",
  "change": "kind_disabled",
  "kinds": ["lockout"],
  "endpoint_id": null,
  "actor_id": "5e3a…",
  "console_url": "https://example.org/editor/security-alerts"
}
```

`delivery_id` is the dedupe key, as for every event. An alert and its summary
are two deliveries.

## Send alerts to Slack

A Slack-format endpoint posts the site's alerts and silencing notices into a
channel as a readable message. It also works with Mattermost, Rocket.Chat
and Discord's `/slack` URL, which accept the same body. You need the admin
role on the site, and an incoming-webhook URL for the channel from your chat
tool (in Slack, an app with **Incoming Webhooks** turned on, then **Add New
Webhook** for the channel).

1. Open **Webhooks** (`/editor/webhooks`) and go to **Add a webhook**.
2. Set **Format** to **Slack (incoming webhook)**. Under it you see "Slack
   endpoints receive security alerts only.", and the event list narrows to
   the `security` group with every event ticked.
3. Paste the channel's URL into **Endpoint URL**. A warning under it reads
   "Slack doesn't check signatures: the URL is the credential. After saving,
   Kiln shows only its host."
4. Untick any events the channel should not get. **Select all** and
   **Reset to defaults** both tick every security event again.
   A Slack endpoint added before `security.blocked_ip` existed does not have
   it ticked: edit the endpoint and tick it if the channel should get
   blocked-address alerts.
5. Click **Add webhook**. The page says "Slack webhook added." The new row
   shows the URL masked (`https://hooks.slack.com/…/9xQz`) and a **Slack**
   badge. It has no signing secret and no **Rotate secret**: Slack checks no
   signature.
6. Click **Ping** on the row. The page says "Test ping queued — see
   deliveries below.", and the channel shows "KilnCMS
   webhook test for `Example`", with your site's name.

From then on each alert of a ticked kind is posted within about a minute.
A lockout on a site named Example arrives as this body:

```json
{
  "text": "Security alert on `Example`: An account was locked out (from `203.0.113.0/24`) · Open the security log: https://example.org/editor/security-log",
  "blocks": [
    {"type": "section", "text": {"type": "mrkdwn", "text": "*An account was locked out (from `203.0.113.0/24`)* on `Example`\n2026-11-10 14:03 UTC"}},
    {"type": "context", "elements": [{"type": "mrkdwn", "text": "<https://example.org/editor/security-log|Open the security log> · `security.lockout`"}]}
  ],
  "unfurl_links": false,
  "unfurl_media": false
}
```

A summary's second line says "From (start) to (end)" of the window, and a
notice links to the security alerts settings instead of the log and, when
alert kinds were turned off, lists them after "Turned off:", each named as
its checkbox on Security alerts is ("Turned off: Account locked out, New
admin"). A notice that the security log keeps events for less time says
"Events are now kept for 90 days; before, for 365 days" and links to the
security log. The message is
in English, like the email. It carries the address only as the site's
[IP setting](#ip-addresses-in-alerts) allows, and no user id. The full
rules for the body are in
[Slack-format endpoints](webhooks.md#slack-format-endpoints).

The format can't be changed after the endpoint is added. To move a channel
to the signed JSON format, or the other way, add a new endpoint and delete
the old one.

What can go wrong:

- **"Slack endpoints can only receive security events"** under the events:
  a non-security event is ticked, for example on an endpoint saved through
  code. Untick it.
- **The ping's delivery says `endpoint returned HTTP 404` or `410`**: the
  channel or the webhook is gone in Slack (`channel_not_found`,
  `channel_is_archived`). `403` means the app lost access. Make a new
  incoming webhook, add it as a new endpoint, and delete this one.
- **`endpoint returned HTTP 400`**: the receiver did not accept the body
  (`invalid_payload`). During a rolling upgrade or after a rollback a node
  running 1.9 sends the Kiln envelope instead; see the upgrade notes in
  [For operators](#for-operators).
- **The URL leaked** (pasted into a ticket, a screenshot): anyone with it can
  post to the channel. Regenerate it in Slack and put the new URL in
  **Edit** → **Endpoint URL** (which sends the site's admins a
  [silencing notice](#silencing-notices), as any URL change does), then
  delete the old webhook in Slack.

## For operators

- **Upgrade.** One additive migration: new tables `security_alert_dispatches`
  and `site_security_alerts`, and `users.notify_on_security_alert` (`NOT NULL
  DEFAULT true`). From the deploy on, every site's member admins get every
  site kind but failed sign-ins, and platform admins get platform alerts. The
  release's upgrade note in the changelog covers rolling deploys and
  rollback: an older release without #2509 cannot load the new
  `security_alert` and `security_notice` notifications or the
  `api_key_reuse_detected` event.
- **Upgrade to the Slack format.** One additive migration:
  `webhook_endpoints.format` (`NOT NULL DEFAULT 'kiln'`) and
  `notifications.details` (nullable). Existing endpoints stay Kiln-format.
  During a rolling deploy a node still on 1.9 may post the Kiln envelope to
  a Slack endpoint (Slack answers 400 and the delivery is retried, usually on
  a new node), and a 1.9 console can tick content events on a Slack endpoint
  (they are posted as a neutral line). **Before rolling back to 1.9**,
  deactivate or delete every Slack-format endpoint: 1.9 sends them the Kiln
  envelope, Slack refuses it, and after 10 exhausted deliveries the endpoint
  is auto-disabled with a silencing notice to the site's admins. The new
  columns can stay; 1.9 ignores them.
- **Rolling deploys and the failed-sign-in count.** From this release a
  site's failed sign-ins are counted over eight rows instead of one (#2639);
  no migration. A node on the new release adds the old single row into its
  total, so failed sign-ins counted by a node still on 1.9 are not lost.
  The other way does not hold: a 1.9 node reads only the single row. For
  the 15-minute window the deploy (or a rollback) falls in, a 1.9 node can
  therefore raise the failed-sign-in alert late, and when it is the node
  that sends the window's summary it reads too low a count: the summary
  shows fewer failed sign-ins than there were, or is skipped (with "the
  failed sign-in tally for its window is gone; no summary sent." in the log
  when the single row has none). Later windows are unaffected once every
  node runs the same release. Nothing needs doing.
- **Upgrade to blocked-address and rate-limit alerts.** One additive
  migration, a new table `platform_security_alerts` (one row, the platform
  kinds a platform admin turned off; empty until someone saves). From the
  deploy on:
  - every site with block rules alerts its admins when a blocked address is
    refused, by default (up to one alert and one summary per 15 minutes; see
    [Blocked addresses](#blocked-addresses-raise-one-alert-per-window));
  - existing webhook endpoints, Slack ones included, do not receive
    `security.blocked_ip` until an admin ticks it. On a site whose alerts go
    only by webhook (admin notifications off, or no admins), the
    **Security alerts reach someone** posture line turns **Review** ("Some
    security alerts on this site reach nobody…") until the event is ticked
    or **Requests from blocked addresses** (then labeled **Blocked
    addresses**) is turned off;
  - platform admins get `api_key_rate_limited`.

  During a rolling deploy, a `blocked_ip` or `api_key_rate_limited` alert
  that a node still on the previous release picks up is logged as "Security
  alert … names an unknown kind; not sent." and stamped, so it is lost.
  Older nodes don't remember verified keys, so a key going over a limit on
  one of them raises nothing. After a rollback, the new event rows read as
  "Unrecognized event (ip_block_refused)" and "Unrecognized event
  (api_key_rate_limited)", a site's stored opt-out of `blocked_ip` is kept
  and its page still saves, and the new table is left unused. **Editing a
  webhook endpoint on 1.9.x drops `security.blocked_ip` from it**: the 1.9
  form lists only the events it knows, so saving sends the list without it,
  and that counts as unticking a security event, which sends the site's
  admins a `webhook_changed` silencing notice. Tick it again after rolling
  forward.
- **Upgrade to the registration-waiting and wrong-host form alerts** (#2515,
  #2503). No migration. From the deploy on, every site raises
  `registration_pending` when someone waiting for approval confirms their
  address (sent by webhook only: the site's admins still get the
  registration notice and its email), and `form_held_wrong_host` the first
  time a form holds an entry whose human-verification check was completed
  on a host this deployment does not serve. Both are on by default.
  Existing endpoints don't receive `security.registration_pending` or
  `security.form_held_wrong_host` until an admin ticks them. On a site whose
  alerts go only by webhook, the **Security alerts reach someone** posture
  line reads **Review** ("Some security alerts on this site reach
  nobody…") until an endpoint ticks them or **Registration waiting** and
  **Form entries held for another host** are turned off.

  During a rolling deploy, an alert of either kind that a node still on the
  previous release picks up is logged as "Security alert … names an unknown
  kind; not sent." and stamped, so it is lost. For `form_held_wrong_host`
  that form does not alert again until retention prunes its
  `form_entry_held_wrong_host` event: check the security log for those
  events after the deploy.
- **Upgrade to the alert for human verification that can't be used**
  (#4017). No migration and no setting. From the deploy on, a site whose own
  human-verification settings can't be used raises `form_check_unusable` at
  the next submission that finds it, by bell and email, by default.
  Existing webhook endpoints, Slack ones included, don't receive
  `security.form_check_unusable` until an admin ticks it. On a site whose
  alerts go only by webhook, the **Security alerts reach someone** posture
  line reads **Review** ("Some security alerts on this site reach nobody…")
  until an endpoint ticks it or **Human verification can't be used** is
  turned off.

  During a rolling deploy, a `form_check_unusable` alert that a node still on
  the previous release picks up is logged as "Security alert … names an
  unknown kind; not sent." and stamped, so it is lost. Its event still
  counts, so the site does not alert again until its settings are saved with
  a change or retention prunes the event: check each site's security log for
  **Human-verification settings can't be used** after the deploy. After a
  rollback those events read "Unrecognized event (form_check_unusable)".
- **Upgrade to platform notices and the four new rate-limit buckets
  (#2809, #2811).** No migration and no setting. From the deploy on, turning
  off `api_key_rate_limited` sends every platform admin a platform notice,
  and a verified key over `media_render`, `preview_api`, `unlock` or
  `feed_join` raises `api_key_rate_limited`. A key over one of the new
  buckets on a node still on the previous release raises nothing.
  - **What v1.13.0 does with a platform notice.** A notice is a dispatch row
    on the channel `platform_notice`, which v1.13.0 cannot load. Its
    delivery trigger does not look at the channel, so it schedules a pending
    notice anyway, and the job fails all 10 of its attempts. Attempts 1 to 9
    each log an `[error]` that begins "Error occurred for
    KilnCMS.Security.AlertDispatch: %{"id" => …}!", says "Error occurred on
    action: deliver_alert." and ends in a `CaseClauseError` that "cannot
    load" the value "for field :channel". The tenth logs nothing. The job is
    then discarded without stamping the row failed: no `failed_at`, no
    `[:kiln_cms, :security, :alert_failed]` event and no "was not delivered
    after its last attempt" line. So the next scheduler run queues a new
    job, and the cycle repeats for as long as the row is less than a day
    old. v1.13.0 never delivers it. Oban's own job-error log lines, and an
    error event per attempt in Sentry when `SENTRY_DSN` is set, may also
    appear.
  - **During a rolling deploy.** Nodes on both releases pick up a pending
    notice. A job on a v1.13.0 node fails as above; a node on this release
    delivers it, and from then on no v1.13.0 trigger matches the row. The
    notice is late, never sent to the wrong people.
  - **A delivered notice is left alone.** A platform notice is written with
    `summary_sent_at` already set (#3496): it has no summary, and without
    the stamp v1.13.0's summary trigger, which leaves out only the `notice`
    channel, would pick it up once delivered and fail it in the same way for
    a day. On v1.13.0 its bell row renders through that release's fallbacks:
    headed "Security alerts were turned down", with the inbox line "Security
    alerts were made quieter", linking to `/editor/security-alerts`.
  - **The sign-out's notice is one too (#3487).** "Sign out everyone on
    every site" writes a platform notice, so everything here applies to it.
    A node on a build of `main` that has platform notices but not #3487
    delivers it in the alert-settings wording: bell "Security alerts were
    turned down", inbox "Security alerts were made quieter", email "Platform
    security alerts were changed" saying "Fewer people may hear about
    security events on this site from now on.", linking to Security alerts.
  - **Before rolling back.** Drain the pending platform notices on a node
    still on this release, and again as the last step before the last such
    node stops: see
    [Drain platform notices before rolling back](#drain-platform-notices-before-rolling-back).
    A notice still waiting when the last new node stops is lost. The
    instance log's event (`platform_alerts_changed` or
    `all_sessions_revoked_everywhere`) is kept either way.
  - **After rolling back.** v1.13.0 renders a delivered notice's bell row
    through its fallbacks, as above, so a sign-out's row links to
    `/editor/security-alerts` rather than the instance security log. That
    page still loads. The event is still on `/editor/instance-security-log`,
    where v1.13.0 lists it as "Unrecognized event
    (all_sessions_revoked_everywhere)".
  - **Stop the failures on v1.13.0 (fallback).** Only for a rollback done
    without the drain, or for the notices the drain reported as not
    delivered: mark the notices still waiting as failed. v1.13.0 would never
    deliver them, and this stops its retries and their error logs:

    ```sql
    UPDATE security_alert_dispatches SET failed_at = now() AT TIME ZONE 'UTC'
    WHERE channel = 'platform_notice' AND alert_sent_at IS NULL;
    ```

    Run before the rollback, it also stops this release from delivering
    them, the drain included: the drain skips a notice marked failed. So run
    it only once you have decided to lose them. This query returns `0` when
    none is waiting to be delivered:

    ```sql
    SELECT count(*) FROM security_alert_dispatches
    WHERE channel = 'platform_notice'
      AND alert_sent_at IS NULL AND failed_at IS NULL;
    ```

    If the installation ran a build of `main` from before #3496, its
    delivered platform notices have no `summary_sent_at`, and v1.13.0's
    summary trigger fails them for a day. Stamp them:

    ```sql
    UPDATE security_alert_dispatches SET summary_sent_at = alert_sent_at
    WHERE channel = 'platform_notice'
      AND alert_sent_at IS NOT NULL AND summary_sent_at IS NULL;
    ```
- **Mail goes through the instance relay** (the `KilnCMS.Mailer`
  configuration), never a site's own SMTP relay: a site admin can change that
  relay, and an alert about the site must not depend on it. Alert mail is
  queued on the `mail` queue like any other.
- **Jobs.** No new queue. Three AshOban jobs on `default`: delivering alerts
  and summaries (each every minute) and an hourly prune at minute 17. A
  delivery is retried up to 10 times; one that still fails is marked failed
  and not tried again. Rows are deleted a day after their window ends, and an
  alert older than a day is never sent. Since #3496 both triggers name the
  channels they deliver, so a row on a channel a later release adds is
  never scheduled on this one: it waits for a node on the release that wrote
  it, or expires. Running the delivery on such a row directly sends and
  stamps nothing; it logs "Security alert (id) has a channel this release
  does not know (…); its alert is not sent here." and fails with "channel …
  is not one this release delivers; left for the release that wrote it".
  The [pre-rollback drain](#drain-platform-notices-before-rolling-back) is
  not a job: it delivers in the process that runs it, through the same
  action, so a job queued for a notice it has delivered finds the row
  stamped and sends nothing.
- **Watch** `[:kiln_cms, :security, :alert_failed]`. It is emitted in two
  cases, each with an `error` log line:
  - an alert could not be claimed (metadata `scope`, `kind`, `reason`), with
    "Security alert … could not be claimed and will not be sent". The event
    and the change that raised it still commit; only the alert is lost.
  - a delivery used its 10 attempts and was stamped failed (metadata
    `scope`, `kind`, `reason: :delivery_exhausted` and `phase`: `:alert`
    when the alert itself was never sent, `:summary` when its window's
    summary was not), with "Security alert (id) ((kind), (phase)) was not
    delivered after its last attempt; it is stamped failed and will not be
    retried." It fires once per dispatch.
- **Watch** `kiln_cms.security.api_key_trip.count`, tagged `result`
  (`unverified`, `debounced`, `noted`) and `bucket`: rate-limit refusals of
  requests that carried a credential. A high `unverified` rate is clients
  over a limit with keys this server has not seen authenticate (forged,
  revoked, or used only on other servers); `noted` is what alerted. See
  [Observability](observability.md#security-log-and-alerts).
- **A reused API key** is recorded as `api_key_reuse_detected` in the key
  owner's site when the owner has exactly one active membership, else in the
  default site; the request's host never chooses. A key over a rate limit
  (`api_key_rate_limited`) is recorded by the same rule. If the event cannot be
  recorded, the platform admins get the plain email this check sent before
  alerts existed, and the log says "API key reuse event for key … not
  recorded (…); mailing the platform admins directly." That email, "A
  drafts-only API key on (site) was used after it was rotated", names the
  key's owner by display name, or as `account <id>` when they have none or
  have been erased, never by email address.
- **Staging.** `mix kiln.staging.scrub` deletes every row of
  `security_alert_dispatches` (`security_alert_dispatches_purged`), so a clone
  never mails production's admins about production's events.
- **Data.** [data-flows.md](data-flows.md) lists what each part stores.

### Drain platform notices before rolling back

A rollback to v1.13.0 loses every platform notice still pending when the
last node on this release stops: v1.13.0 cannot load the row, so it never
sends it (see the platform-notice upgrade note above). A platform notice is
written when a platform admin turns a platform alert kind off, or signs out
everyone on every site. The drain sends each pending one now, through the
alert trigger's own delivery, so you can roll back without losing any. You
need shell access to a node still running this release; it takes no account
and no role. It runs as Kiln's operator system actor, which may read pending
platform notices and deliver them, and nothing else
([policy matrix](policy-matrix.md)).

1. **See what is waiting.** On a node still on this release, run a dry run:

   ```bash
   bin/kiln_cms rpc 'KilnCMS.Release.drain_platform_notices(dry_run: true)'
   ```

   From a source checkout, `mix kiln.security.drain_platform_notices --dry-run`
   does the same. It sends nothing, and prints one line per pending notice,
   a summary, and a verdict:

   ```text
   Platform notice 0b6f1c2e-… (raised 2026-11-28T09:14:03Z): would be delivered
   Platform notices: would deliver 1, 0 already delivered, 0 failed, 0 too old, 0 marked failed
   1 waiting: run this again without the dry run, on a node on this release, before rolling back.
   ```

   With nothing pending it prints the summary and "None is waiting: rolling
   back now loses no platform notice."

2. **Deliver them.** Run it again without the dry run:

   ```bash
   bin/kiln_cms rpc 'KilnCMS.Release.drain_platform_notices()'
   ```

   (or `mix kiln.security.drain_platform_notices`). Each notice is delivered
   the way the trigger delivers it: a bell row for every platform admin and
   an email each, queued on the `mail` queue. The bell rows and the queued
   mail are rows v1.13.0 reads, so they survive the rollback. The verdict
   should read "None is waiting: rolling back now loses no platform notice."

3. **Roll back, draining once more at the end.** Start the rollback. As the
   last step before the last node on this release stops, run step 2 again:
   a notice raised after the first run, by a platform admin still working,
   is pending again. While any node on this release runs, its trigger also
   delivers such a notice within a minute.

The drain is safe to run beside the scheduler and beside another drain.
Each delivery locks the row and re-checks that it is unsent, so a notice is
never delivered twice; one that another run delivered between the drain's
read and its lock is reported as already delivered. It never prints a
recipient, an address or a name: a notice is named by its id and when it
was raised.

**Exit status.** It exits `0` when nothing is left waiting, and on a dry run,
which delivers nothing. It exits `1`, after printing the report, when any
notice could not be delivered, so a scripted rollback stops there:

```bash
bin/kiln_cms rpc 'KilnCMS.Release.drain_platform_notices()' && ./deploy-previous-release
```

The exit ends only the call: the serving node keeps running.

**What each line means.**

| Line ends with | Meaning | What to do |
|---|---|---|
| `delivered` | Sent now. | Nothing. |
| `would be delivered` | Dry run: pending, and would be sent. | Run without the dry run. |
| `already delivered by another run` | The trigger, a v1.13.0 job or another drain sent it first. | Nothing. |
| `could not be delivered (…); left pending` | The delivery failed. The parentheses name the error's kind only (an Ash error class and the errors inside it, or `exit (timeout)` and the like), never its message. The notice is left as it was, and the application log has "platform notice drain could not deliver notice (id): (kind)". | Fix what the error points at and run the drain again. The verdict says "N still waiting: rolling back now loses them." |
| `raised over a day ago; not sent` | The trigger no longer sends a notice that old, and neither does the drain. | Nothing; it expires. v1.13.0 does not retry it either. |
| `marked failed earlier; not sent` | Its delivery used up its attempts earlier, or someone ran the fallback SQL. The drain refuses it. | Nothing to deliver; the instance log keeps the event. |

**What can go wrong.**

- **"This needs the running application (its job queue, media fetching and
  caches), and this node has not started it."** You ran it through
  `bin/kiln_cms eval`. Delivery queues mail and writes bell rows, which
  needs the running node. Nothing was sent, and the command exits `1`. Use
  `bin/kiln_cms rpc`.
- **An `Ash.Error.Forbidden` raised before any line prints.** The
  operator system actor was refused the read of pending notices. The drain
  raises rather than reading that as "nothing waiting".
- **You run it on a node already on v1.13.0.** That release has no
  `KilnCMS.Release.drain_platform_notices/1`, and the `rpc` call fails with
  an undefined-function error. Run it on a node still on this release; once
  the last such node has stopped, only the
  [fallback SQL](#for-operators) is left.

### Running more than one server

The gates in front of blocked-address and rate-limit alerts are kept in each
server's memory, so a cluster behaves differently from one server in three
ways.

- **Most request-rate limits are per server.** Every request-rate limit
  (`KilnCMSWeb.RateLimit`) except sign-in (`auth`), registration (`register`)
  and unlock (`unlock`) is counted in each server's memory, every other limit
  that raises `api_key_rate_limited` included. (`unlock` is counted in the
  database, but the gate that notes a key over it is still per server.) (The per-account budgets, such as
  sign-in lockout and invitations, are shared through the database and don't
  multiply.) Behind a load balancer an address can make up to N times the
  configured number of requests on N servers before it is refused, so a key goes over a limit, and
  alerts, less often than the numbers suggest.
- **A rate-limit alert needs the refusing server to know the key.** It is
  raised only when that server [verified the key](#api-keys-over-a-rate-limit)
  recently: it forgets a key between 2.5 and 5 minutes after the key's last
  successful request there. On `/api`, `/gql` and `/mcp` it normally has, with
  or without session affinity: the server that refuses an address is the one
  that let the address's earlier requests through, and it checked the key on
  each of them that carried it. No alert is raised when:
  - the refusal is on an image transform, a plugin route or the lock page's
    `POST /_unlock` (none checks a key), the change feed's connect budget
    (`feed_join`, charged before the feed checks the key) or the ActivityPub
    inbox (which counts against the `api` limit without checking a key), and
    the key's earlier API use landed on another server;
  - the address's limit was used up by requests that did not carry the key,
    such as other clients behind the same egress address;
  - the server's key cache restarted on its own while its rate-limit counts
    did not, or the server runs a release that does not remember keys (see
    the rolling-deploy note above).

  On a server running this release, these refusals show up as `unverified`
  on `kiln_cms.security.api_key_trip.count`. Why the servers do not share what
  they remember is argued in [ADR 0053](decisions/0053-rate-limit-alerts-trust-a-node-local-verified-key-cache-never-a-check-on-the-refusal-path.md).
- **A blocked-address summary can count more than 20.** Each server lets at
  most 20 client networks per site through per 15-minute window, and a
  network is recorded once per window across all servers. When the blocked
  clients are spread over the servers, the window's summary can count up to
  about 20 times the number of servers. It is "about" because each server
  starts its window by its own clock, and the summary's window starts by the
  database's.
- **Automatic rules from before the upgrade still alert.** A rule records who
  added it in `ip_block_rules.source`, a column the upgrade adds with
  `admin` as its default, and nothing is backfilled. So a temporary rule the
  scanner guard added before the upgrade, or added by a node still on the
  previous release during a rolling deploy, reads as an admin's and its
  refusals alert until it expires (`KILN_SCANNER_BLOCKING_BLOCK_MINUTES`,
  60 minutes by default, at most 7 days). Remove such a rule on
  `/editor/ip-blocks` to stop it sooner. During the deploy, a node still on
  the previous release that sends a window's summary also counts the
  scanner guard's refusals in it. Rolling back is safe: the previous release
  ignores the column, and alerts on every rule again.

## For developers

- `KilnCMS.Security.Alerts`: the kinds, `classify/2` (an event to the alerts
  it raises; pure), the recipients, the IP display rule and the failed sign-in
  tally. The tally is spread over `failed_sign_in_shards/0` rows by
  `KilnCMS.Accounts.ThrottleStore.count_sharded/5`, and read back with
  `failed_sign_in_total/2`. `KilnCMS.Security.AlertTrips` lets one crossing
  per node and window try to claim the alert; `KilnCMS.Security.AlertGate`
  keeps it to one across nodes.
- Whether a site's alerts reach anyone is a line on the
  [security posture](security-posture.md#security-alerts) page
  (`core.security_alerts_reach_someone`).
- `KilnCMS.Security.Changes.RaiseAlert`: the last change on
  `KilnCMS.Security.Event`'s `:record`; claims windows through
  `KilnCMS.Security.AlertGate` and writes derived notices.
- `KilnCMS.Security.AlertDispatch`: one row per alert window or notice, and
  the AshOban triggers that deliver it through
  `KilnCMS.Security.Changes.DeliverAlert` and `KilnCMS.Security.AlertMail`.
  Its `channel` is a `KilnCMS.Types.KnownAtom` (#3496), so a channel a later
  release adds loads as a `KilnCMS.Types.UnknownAtom` instead of failing the
  read, and each trigger's `where` names the channels it handles:
  `:deliver_alert` `[:site, :platform, :notice, :platform_notice]`,
  `:deliver_summary` `[:site, :platform]`. **A new channel goes into the
  attribute's `one_of` and the `:deliver_alert` list together**, and into
  the `:deliver_summary` list only if it has a summary;
  `test/kiln_cms/security/alert_dispatch_unknown_channel_test.exs` fails
  when a channel in `one_of` is not scheduled. This release is the
  `KnownAtom` switch for `channel`, so the next channel can ship in the
  release after it, no sooner
  ([New values in an atom column](releasing.md#new-values-in-an-atom-column)). A job
  for a row its trigger no longer matches, an unknown channel included, is
  cancelled on its first attempt by AshOban's worker, with nothing logged.
  A platform notice is inserted with `summary_sent_at` set, so no summary
  trigger, this release's or v1.13.0's, ever matches it.
- `KilnCMS.CMS.SiteSecurityAlerts`: the settings row, through
  `CMS.list_site_security_alerts/1`, `CMS.save_site_security_alerts/2`,
  `CMS.update_site_security_alerts/2` and `CMS.reset_site_security_alerts/1`
  (admin only). `:save` writes every field it is not given back to its
  default, so pass all three.
- `KilnCMS.Security.BlockedIpAlert.note/5`: called by every edge that refuses
  a blocked address (`KilnCMSWeb.Plugs.IpBlock`, `KilnCMSWeb.IpBlock`) with
  the rule and its source that `KilnCMS.Security.IpBlocklist.match/2`
  returned (`{:blocked, rule, source}`, an admin's rule preferred where
  several match). A source other than `:scanner_guard` is treated as
  `:admin`, so a kind of rule added later alerts rather than passing
  unnoticed. `blocked?/2` has no side effect, so the scanner guard asking it
  raises nothing.
- `KilnCMS.CMS.IpBlockRule`'s `source` (`:admin` or `:scanner_guard`) is set
  by `KilnCMS.CMS.Changes.SetIpBlockSource` from the actor, never from input:
  only the scanner guard's system actor writes `:scanner_guard`.
  `KilnCMS.Security.Alerts.classify/2` raises nothing for an
  `ip_block_refused` whose metadata has `"source" => "scanner_guard"`, and
  the summary counts through the same function.
- `KilnCMS.Security.ApiKeyTrip`: the node-local cache of verified keys
  (`remember/2`, called by `KilnCMSWeb.Plugs.ApiKeyAuth` and, on `/mcp`, by
  `KilnCMSWeb.Plugs.RememberApiKey` once `KilnCMSWeb.Plugs.RequireApiKey` has
  verified the key) and `note/2`, called from the refusal
  branch of `KilnCMSWeb.Plugs.RateLimit`,
  `KilnCMSWeb.Plugs.GraphqlBatchLimit` and
  `KilnCMSWeb.Plugs.McpBatchLimit`, and by the two places that check a
  limit themselves rather than through the plug:
  `KilnCMSWeb.MediaTransformController` (`:media_render`) and
  `KilnCMSWeb.FeedStream.JoinBudget` (`:feed_join`). `buckets/0` lists the
  limits it covers. A new rate-limited API surface that should alert needs
  its bucket there, a key that reaches `remember/2`, and, when it calls
  `KilnCMSWeb.RateLimit.check/2` directly, its own `note/2` call in the
  refusal branch: adding the bucket alone does nothing there.
- `KilnCMS.Security.PlatformAlertSettings`: the platform's one settings row,
  through `KilnCMS.Security.list_platform_alert_settings/1` and
  `KilnCMS.Security.save_platform_alert_settings/2` (platform admins only).
  `:save` takes the whole `disabled_kinds` list; only
  `KilnCMS.Security.Alerts.platform_optional_kinds/0` may be added, and a
  save adding another kind is refused with "has alert kinds that cannot be
  turned off". `KilnCMS.Security.Alerts.platform_enabled?/1` is what
  delivery asks. A save that newly turns a kind off writes a platform notice
  through `KilnCMS.Security.Changes.NoticePlatformAlertSettings`, which
  compares against the row read `FOR UPDATE` before the write and calls
  `KilnCMS.Security.AlertGate.insert_platform_notice!/1` in the save's
  transaction. The saved record's `__metadata__.platform_notice?` says
  whether this save wrote one. Its dispatch row has channel
  `:platform_notice`, scope `platform_notice:<id>` and the default org; its
  changes are `KilnCMS.Security.Alerts.platform_notice_changes/0`
  (`platform_kind_disabled`, `site_security_log_retention_lowered`, written
  with the `site_id`, `days` and `previous_days` by
  `KilnCMS.CMS.Changes.RecordSecurityLogRetentionChange` in the save's
  transaction when `KilnCMS.Security.Alerts.member_admins?/1` is true, and
  `all_sessions_revoked_everywhere`, written
  with a `count` by `KilnCMS.Accounts.SignOutEveryone` in the sign-out's
  transaction, #3487, and `second_factor_reset_from_server`, written with a
  `user_id` by `KilnCMS.Accounts.Changes.AnnounceServerReset` in the reset's
  transaction, #3844), kept apart from `notice_changes/0` so neither `insert_notice!/2` nor
  `insert_platform_notice!/1` accepts the other's (both raise
  `ArgumentError`).
- `KilnCMS.Security.AlertText`: the kind and change labels and the
  one-line headline, gettext'd. `AlertText.setting_label/1` is a kind's name
  as its checkbox says it ("Account locked out", not "An account was locked
  out"): the one source for the Security alerts page's checkboxes and for
  the kinds a notice's email and Slack message list (#3495). A kind with no
  setting falls back to `AlertText.kind_label/1`. The inbox renders it in the reader's locale
  from `Notification.details` (the values `AlertText.details/1` keeps: phase,
  kind, channel, change, kinds, count, display IP, display block rule, event
  type);
  `KilnCMS.Security.AlertMail` and `KilnCMS.Webhooks.SlackFormat` pin English.
  `KilnCMSWeb.NotificationText.excerpt/1` picks the line for a row.
- `KilnCMS.Notifications.unread_platform_alert_count/2`: the number behind
  the "unread platform alerts" entry. Platform alert rows carry
  `content_type` `"platform_security_alert"`
  (`KilnCMS.Notifications.platform_alert_content_type/0`); site alert rows
  keep `"security_alert_dispatch"`.
- `KilnCMS.Webhooks.SlackFormat.render/2` builds a Slack-format endpoint's
  body; `KilnCMS.Webhooks.display_url/1` masks a webhook URL for display.
- `KilnCMS.Webhooks.enqueue_security!/4` delivers one `security.*` event to
  one endpoint; `KilnCMS.Webhooks.dispatch/4` never sends them, so they do
  not reach automation, federation, the CDN purge or the change feed.
- `security` is a reserved webhook namespace
  (`KilnCMS.CMS.WebhookEndpoint.reserved_namespaces/0`): a new content type
  cannot be named `security`.
- The test suite runs with `config :kiln_cms, KilnCMS.Security.Alerts,
  enabled: false`, so recording an event claims no window. A test about
  alerts turns it on in an `async: false` module. It is a test seam, not a
  production setting.
- Authorization: see *Security alerts* in [policy-matrix.md](policy-matrix.md).

## Troubleshooting

| You see | Meaning |
|---|---|
| No alerts at all on a site | **Notify this site's admins by bell and email** is off, or the kind is off. (A site with no member admins sends its alerts to the platform admins.) The **Security alerts reach someone** line on [Security posture](security-posture.md#security-alerts) says which. |
| A failed-sign-in alert says 11 or 12, not 10 | Several failed sign-ins arrived together and the first to see the threshold crossed saw more than 10. One alert is still sent. |
| An alert email is missing, the bell row is there | You muted the email in **Your settings**. Platform alerts and notices ignore the mute. |
| A platform alert is not in the bell | Platform alerts are listed in the default site's bell and inbox. In another site's console the bell shows only "N unread platform alerts": select it to open the default site's inbox. Alerts raised before this release are not counted there. |
| "Couldn't reveal that URL." on Webhooks | The endpoint was deleted after the page loaded, or you are no longer an admin of the site. Reload. |
| A Slack endpoint was auto-disabled after an upgrade or rollback | A node running 1.9 sent it the Kiln envelope and Slack refused it. Once every node runs this release, tick **Active** on the endpoint. |
| Several events, one alert | They fell in one 15-minute window. The summary follows about a minute after the window closes. |
| A blocked-address alert every 15 minutes | A blocked client keeps trying against a rule an admin added. Untick **Requests from blocked addresses** on Security alerts to stop the alerts, or remove the rule on `/editor/ip-blocks` if it is no longer wanted. |
| A blocked-address alert names a rule with the note **Automatic: scanner 404s** | The scanner guard added it before the upgrade to this release, or a node still on the previous release added it during the deploy. It reads as an admin's rule and alerts until it expires (`KILN_SCANNER_BLOCKING_BLOCK_MINUTES`, 60 minutes by default). Remove it to stop the alerts sooner. |
| Refusals in the security log but no blocked-address alert | The rule that matched is one the scanner guard added: its `ip_block_refused` events have `source` `scanner_guard`, and raise nothing by design. |
| A blocked-address summary counts far fewer than the refusals | The summary counts client networks (at most 20 per server per window), not requests. `kiln_cms.ip_block.refused.count` counts every refusal. |
| An API key went over a rate limit and no alert came | That server no longer remembered the key (it forgets one between 2.5 and 5 minutes after the key's last successful request there; see [API keys over a rate limit](#api-keys-over-a-rate-limit)), the route was `/ws/gql`, the limit is not one of the [nine covered](#api-keys-over-a-rate-limit), the key was revoked in the meantime, or a platform admin turned the kind off. |
| An API key alert for a client that did nothing wrong | Limits are per address: someone else behind the same NAT or proxy used up the limit. |
| "Security alerts reach someone" says some alerts reach nobody after an upgrade | Alerts go only by webhook on this site, and no endpoint has `security.blocked_ip` (or, from #2503, `security.form_held_wrong_host`; from #4017, `security.form_check_unusable`) ticked. Tick it, or untick **Requests from blocked addresses** (**Form entries held for another host**, **Human verification can't be used**). `security.registration_pending` counts only when the site also has no one to get the registration notice (no standing platform admin and no standing site admin, #2515): tick it, give the site a standing admin, or untick **Registration waiting**. |
| Form entries are held as "the check couldn't be verified" and no alert came | The site already had its one alert since the settings were last saved: look for **Human-verification settings can't be used** in the security log. Or the cause is one that [doesn't send the alert](human-verification.md#what-does-not-send-the-alert), such as a provider outage, or the kind was off when the event was recorded. |
| "You don't have permission to change this site's security alerts." | Your role on the site was lowered while the page was open. Reload. |
| "The security alert settings could not be saved." | The save failed, for example because its notice could not be written; nothing changed. Try again, and check the application log. |
| "can only be changed by the account holder" | Someone other than the account holder tried to change its security alert email setting. |
| A notice you did not expect | Someone turned a kind off, switched admin notifications off, changed a security webhook, removed or demoted an admin, or changed the mail relay. `actor_id` in the webhook payload, and the security log, say who. |
