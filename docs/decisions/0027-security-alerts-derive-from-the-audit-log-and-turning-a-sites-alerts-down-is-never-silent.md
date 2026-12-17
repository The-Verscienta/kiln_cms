# 0027. Security alerts derive from the audit log, and turning a site's alerts down is never silent

- **Status** — accepted (2026-11-12); amended 2026-11-27 by
  [#2811](https://github.com/The-Verscienta/kiln_cms/issues/2811) (turning
  off a platform kind sends a platform notice, see "Amendment"); amended
  2026-11-28 by [#3496](https://github.com/The-Verscienta/kiln_cms/issues/3496)
  (how a platform notice survives an older release, see "Amendment
  (2026-11-28)"); amended 2026-11-28 by
  [#3487](https://github.com/The-Verscienta/kiln_cms/issues/3487) (a platform
  notice also covers a platform act every platform admin must hear of, see
  "Amendment (2026-11-28, #3487)"); amended 2026-12-16 (a shorter site
  security log window sends a site notice and, when the site has member
  admins, a platform notice, see "Amendment (2026-12-16)").
- **References** — [#2245](https://github.com/The-Verscienta/kiln_cms/issues/2245)
  (owner decisions D1–D7 of 2026-11-08, the 2026-11-09 answers, OC-1 to OC-3
  of 2026-11-10 and the two 2026-11-12 decisions, all in its comments; PRs
  #2638, #2650, #2793, #2806, #2808), [#2642](https://github.com/The-Verscienta/kiln_cms/issues/2642),
  [#2643](https://github.com/The-Verscienta/kiln_cms/issues/2643);
  [ADR 0011](0011-each-organization-gets-its-own-console-origin-under-the-console-host.md)
  and threat-model residual risk 16 for why platform alerts stay in one
  console; [ADR 0026](0026-the-ip-block-list-fails-open-and-covers-dynamic-routes-only.md)
  for why a blocked-address event records no address.
- **Changelog** — [1.9.0](../changelog/v1.9.0.md#security-alerts) (Added:
  #2638, #2650), and the Unreleased section of
  [CHANGELOG.md](../../CHANGELOG.md) (#2793, which closed #2642; #2806;
  #2808).

## The problem

Kiln already wrote a security log (`KilnCMS.Security.Event`). Security alerts
tell an admin about some of those events while they still matter: a new admin,
a lockout, a removed second factor, a changed identity provider, a stolen API
key used again, a blocked address, an API key over a rate limit. Four choices
decide whether the alerts can be trusted, and each has a cheaper answer that
a later reader will be tempted by:

- **Where an alert comes from.** Each emit site could raise its own alert
  next to its own log line.
- **What happens when someone turns the alerts down.** An intruder holding an
  admin's session turns the alerts off before doing anything else.
- **Who hears.** A platform admin is admin on every site, so "every admin of
  the site" means every platform admin hears every site's lockouts.
- **What an alert costs the action it reports on, and the request path.**
  Alerts are about floods (failed sign-ins, blocked addresses, keys over a
  limit) and about writes that must not fail (a role grant, a key rotation).

## Decision

### Alerts are derived from the audit log, never emitted beside it

`KilnCMS.Security.Changes.RaiseAlert` is the last change on
`KilnCMS.Security.Event`'s `:record`. It asks the pure
`KilnCMS.Security.Alerts.classify/2` which alerts and notices the event
raises, and claims them in the event's own transaction. There is no second
emitter: a rolled-back event raises nothing, an event that was never written
claims nothing, and a summary re-classifies a closed window's events with the
same function, so the alert and its count cannot disagree about what counts.

The two kinds that need a new trigger got one as a security event first:
`ip_block_refused` (`KilnCMS.Security.BlockedIpAlert`) and
`api_key_rate_limited` (`KilnCMS.Security.ApiKeyTrip`), alongside
`api_key_reuse_detected` (`KilnCMS.Accounts.ApiKeyReuse`). Each is in the log
whether or not its alert is turned on; a kind turned off is dropped at
delivery, not at recording.

### A claim never fails the action it reports on, unless it must

`KilnCMS.Security.AlertGate.claim/6` is one `INSERT … ON CONFLICT (scope,
kind, window_index) DO NOTHING` in the caller's transaction:

- **Windows are fixed, 15 minutes, on the database clock**
  (`floor(epoch_ms / window_ms)`, `KilnCMS.Security.Alerts.window_ms/0`), so
  two nodes with skewed clocks claim the same row. The first event of a kind
  in a window gets the dispatch row; every later one finds it taken and is
  left for the window's summary. Each kind has its own window, per site for
  site kinds and one for the installation for platform kinds.
- **Best effort by default.** The insert runs under a savepoint with a
  two-second `lock_timeout`. A failure rolls back to the savepoint, is logged,
  emits `[:kiln_cms, :security, :alert_failed]`, and the emitter's write
  commits: losing one alert is better than losing the role grant that raised
  it.
- **Required for a stolen key's reuse.** `KilnCMS.Accounts.ApiKeyReuse`
  records with `alert_required: true`: the claim raises, the event is not
  written, and the module falls back to the plain email it sent before alerts
  existed. A reuse is never left unannounced.
- **No Oban insert in the emitter's transaction.** The dispatch row is the
  queue. `KilnCMS.Security.AlertDispatch`'s AshOban triggers find it within a
  minute and deliver it through `KilnCMS.Security.Changes.DeliverAlert`, up to
  10 attempts, then stamp it failed and emit `alert_failed` again.
- **Delivery reads fail loudly.** `DeliverAlert` makes every read with
  `authorize_with: :error`, so a lost grant raises and the job retries rather
  than reading as "nobody to tell". A summary whose failed-sign-in tally is
  gone is logged and skipped, never sent as zero.

### Floods are thinned before they reach the database

- **Failed sign-ins** are counted per site, never per address or account,
  which the attacker chooses. The tally is spread over 8 shard rows
  (`KilnCMS.Accounts.ThrottleStore.count_sharded/5`, #2806) in two
  autocommitted statements: an upsert on a random shard, then a separate sum.
  Because each attempt sums after its own increment committed, the one that
  commits last sees every increment, so at least one attempt reaches the
  threshold; a single CTE would not, since its snapshot predates its own
  write. `KilnCMS.Security.AlertTrips` lets one crossing per node and window
  through, and the claim keeps it to one across nodes. The threshold is 10 in
  a window (`Alerts.failed_sign_in_threshold/0`).
- **Blocked addresses** pass node-local gates first
  (`KilnCMS.Security.BlockedIpAlert`): a site cap of 20 client networks per
  window, read before it is charged, then one per network. What passes is
  recorded off the request path and sampled once per network per window
  across the cluster.
- **API keys over a rate limit** are noted only for a key this node has
  verified (`KilnCMS.Security.ApiKeyTrip`): a cache of SHA-256 hashes of keys
  that authenticated here in the last five minutes, written only after the
  plaintext checked out. The gate is keyed on the verified key's id, never on
  the presented string, so an attacker sending a fresh forged key per request
  costs one hash and one ETS read, and cannot use up the real key's alert.

### Who hears

- **Site alerts** go to `KilnCMS.Security.Alerts.site_recipients/1`: the
  site's member admins, or the platform admins when it has none (OC-1,
  #2650). A platform admin is not a member admin, so on a site that has
  member admins the platform admins never hear its site alerts. The literal
  reading of decision 2 ("member admins only") left the most common
  deployment, one site run by a platform admin with no membership, with
  nobody to tell.
- **Platform alerts** (`new_admin` at platform level,
  `platform_role_changed`, `new_api_key`, `api_key_abuse`,
  `api_key_rate_limited`) go to every platform admin by bell and email and
  never by webhook (OC-3): the only endpoints that could carry them are the
  default site's, whose admins need not be platform admins. Their bell rows
  live in the default site. Another site's console shows only a content-free
  count (`KilnCMS.Notifications.unread_platform_alert_count/2`), because that
  console is an origin where the site's own admin may run script when no
  console host is set (residual risk 16, ADR 0011).
- **Keys are attributed to the owner, never the Host.** Reuse and rate-limit
  events are recorded in the key owner's site when the owner has exactly one
  active membership, otherwise in the default site
  (`KilnCMS.Security.ApiKeyTrip.owner_org_id/1`). `new_api_key` is a platform
  kind because keys are global and only platform admins mint them.
- **Mutes.** A site alert's email respects the recipient's
  `notify_on_security_alert`; the bell row is still written. Platform alerts
  and notices ignore the mute. A site's `notify_admins` off silences its site
  alerts' bell and email (webhooks still go) and raises a notice.

### Turning a site's alerts down is never silent

Each change in `KilnCMS.Security.Alerts.notice_changes/0` raises an
`alerts_silenced` notice: a kind turned off, admin notifications turned off,
a `security.*`-subscribed webhook changed, removed, re-keyed or auto-disabled,
another person removing, demoting or ending the admin grant of a site admin,
and a person changing the site mail relay. A notice:

- **fails closed**: `AlertGate.insert_notice!/2` raises, so the change that
  would have gone unannounced rolls back with it
  (`KilnCMS.Security.Changes.NoticeAlertSettings`,
  `KilnCMS.Security.Changes.NoticeWebhookSilenced`, and the derived notices in
  `RaiseAlert`, all in the change's transaction);
- **cannot be muted or turned off**, and is never grouped into a window;
- **goes to the site-alert recipients** (OC-2), including the OC-1 fallback,
  and to the site's webhooks subscribed to `security.alerts_silenced`.

Alert mail goes through the **instance** relay (`KilnCMS.Security.AlertMail`),
so a site admin cannot reroute it by changing the site's relay; changing that
relay is itself a notice.

**The platform toggle** (amended by #2811, below). `api_key_rate_limited` is the
only optional platform kind (`Alerts.platform_optional_kinds/0`, stored in
`KilnCMS.Security.PlatformAlertSettings`). Turning it off raises no site
notice: a site notice goes to one site's admins, and this is the
installation's setting, which only platform admins can read or write. It is
recorded in the instance security log as `platform_alerts_changed`, which only platform
admins read. It is optional at all because a key over a per-address limit can
be routine for clients that batch or share an egress address.

### Defaults and fail directions

- **Every kind starts on except `failed_sign_ins`**, whose 10-in-15-minutes
  threshold ordinary typos reach on a busy site. Settings store opt-outs
  (`disabled_kinds`), so a kind a later release adds starts on, as
  `blocked_ip` did (owner decision 2026-11-12).
- **Addresses are masked by default**: an IPv4 address to its `/24`, IPv6 to
  its `/48` (`Alerts.display_ip/2`), and a block rule widened the same way
  (`Alerts.display_rule/2`), unless the site opts into `include_full_ip`.
  Platform alerts always mask. A blocked-address event records no address at
  all, only the rule and the surface (owner decision 2026-11-12), so ADR
  0026's "nothing logs the address" still holds.
- **A setting that cannot be read errs toward alerting.** Unreadable site
  settings are `Alerts.unreadable_settings/0`: every kind on,
  `failed_sign_ins` included, addresses masked. An unreadable platform
  setting treats `api_key_rate_limited` as on.

## Rejected

- **An alert emitter per feature.** Every emit site would need its own
  debounce, recipients and fail rule, and the next feature would forget one.
  Deriving from the log also means the log is the proof of what an alert
  said.
- **Oban `unique` for the debounce.** It takes a try lock that can raise
  inside `Event :record`, failing the very action being reported. A
  dedicated table with `ON CONFLICT DO NOTHING` cannot.
- **Enqueuing the delivery job in the emitter's transaction.** One more write
  that can fail a role grant. The cost of polling is up to a minute of delay.
- **Site alerts to every admin, platform admins included.** On an installation
  with many sites, each platform admin would hear every site's lockouts and
  learn to ignore them.
- **Platform alerts by webhook.** Not without a platform-admin-only
  subscription; the default site's endpoints would show its admins every
  site's admin changes and key names.
- **Merging platform alerts into each site's bell.** See ADR 0011: the rows
  would render in an origin a site admin may control.
- **A silencing notice that can be muted, or that is best effort.** The person
  turning alerts down is the one an intruder would be; a notice they can
  suppress, or one that is lost when its write fails, tells nobody.
- **Gating API-key trips on the presented key.** Each forged string would get
  its own gate (unbounded writes), or forged strings would share one and
  silence the real key.
- **Folding rate-limit trips into `api_key_abuse`.** A routine trip would
  claim the window and push a stolen key's reuse alert into a summary up to
  15 minutes later.

## Consequences

- An alert arrives within about a minute, not at once. A best-effort claim
  that fails loses that alert, and only that alert; `alert_failed` and the
  error log are the signal.
- Fixed windows mean 10 failed sign-ins that straddle a quarter hour can stay
  under the threshold in both windows.
- The node-local gates are per node: on N nodes a flood can record up to N
  times the per-node cap, and a key is "verified" only on the node it
  authenticated on.
- A site with no member admins sends its alerts to every platform admin, in
  that site's bell. Platform admins cannot opt out of platform alerts other
  than `api_key_rate_limited`.
- Turning `api_key_rate_limited` off notifies every platform admin by a
  platform notice (since #2811, see "Amendment"); before that, the instance
  log was the only record.
- Whether a site's alerts reach anyone is checked by the security posture
  line `core.security_alerts_reach_someone`
  (`KilnCMS.Security.Posture.Checks.SecurityAlerts`).

## Amendment (2026-11-27, #2811): the platform toggle is not silent either

The exception above is closed. Turning off a kind in
`Alerts.platform_optional_kinds/0` now writes a **platform notice**
(`change` `platform_kind_disabled`, the kinds newly turned off, the actor's
id), with the same rules as a site's notice:

- **Fails closed.** `KilnCMS.Security.Changes.NoticePlatformAlertSettings`
  writes it through `AlertGate.insert_platform_notice!/1` in the save's
  transaction; a notice that cannot be written fails the save and rolls back
  its `platform_alerts_changed` event.
- **Every platform admin hears it**, the actor included (a hijacked session is
  the case it is for, and a single-admin installation would otherwise hear
  nothing), as `Alerts.platform_recipients/0` stands at delivery, by bell in
  the default org and by email. No setting or mute applies.
- **No webhook and no summary**, like a platform alert. Its dispatch channel is
  `:platform_notice`, and its changes (`Alerts.platform_notice_changes/0`) are
  kept apart from the site's so neither path can write the other's.

Turning a kind back on, or saving it unchanged, raises nothing.

## Amendment (2026-11-28, #3496): a platform notice on a release that cannot load it

Adding `:platform_notice` to `AlertDispatch.channel`'s `one_of` while the
column was plain `:atom` broke the two-step rule for atom columns
([releasing.md](../releasing.md#new-values-in-an-atom-column)): v1.13.0 cannot
load the row, and its delivery trigger, which does not look at the channel,
schedules it anyway. Each job fails all ten attempts on the load and is
discarded without `failed_at` or the `alert_failed` event, so the scheduler
queues another while the row is under a day old, and the notice is never
delivered there. A delivered notice met v1.13.0's summary trigger, which
leaves out only `notice`, and failed the same way. That residue stays: a
rollback to v1.13.0 loses a pending notice, and an operator stops the retries
by stamping `failed_at` ([For operators](../security-alerts.md#for-operators)).

From this release:

- **Stamped at birth.** A platform notice is inserted with `summary_sent_at`
  set (`AlertGate`'s notice SQL), so no summary trigger, this release's or
  v1.13.0's, matches it once delivered. At the insert rather than at
  delivery, so it holds whichever code delivers the row.
- **Allow-lists, not exclusions.** `:deliver_alert` names
  `[:site, :platform, :notice, :platform_notice]` and `:deliver_summary`
  `[:site, :platform]`. A channel a later release adds is never scheduled
  here, and a new channel must join `one_of` and the delivery list together
  (a test enforces it).
- **`KnownAtom`.** `channel` loads an unknown value as `UnknownAtom`. A
  delivery run straight on such a row logs, sends nothing and fails without
  stamping, leaving the row to the release that wrote it.

This release is the switch step for the column, so the next channel can ship
in the release after it. No migration.

## Amendment (2026-11-28, #3487): a platform act every platform admin must hear of

A platform notice was, until now, only about alerts being turned down. "Sign
out everyone on every site" (#2491, `KilnCMS.Accounts.SignOutEveryone`)
turns nothing down, but it has the same threat: a platform admin session
taken over can run it, sign every real admin out, keep its own session, and
leave a record only in the instance security log, which nobody is told of.
So a platform notice now also covers **a platform act every platform admin
must hear of**, and `Alerts.platform_notice_changes/0` gains
`all_sessions_revoked_everywhere`, with the `count` of sessions signed out.

This stretches `alerts_silenced`: the dispatch keeps that kind, and the
`:platform_notice` channel, although nothing was silenced. A kind or channel of
its own would have needed its own recipients, delivery and fail rule, for a
row that needs exactly what a platform notice already guarantees, and a new
channel cannot ship in the release that adds it (the #3496 amendment above). Everything that tells the two apart reads the
notice's `change`: the bell's headline (`KilnCMSWeb.NotificationText`), the
link (`KilnCMS.Notifications.Link`, to `/editor/instance-security-log`), and
the email's subject, body and link (`KilnCMS.Security.AlertMail`).

The rules above hold unchanged: written in the act's transaction, so a
notice that cannot be written undoes the act
(`KilnCMS.Accounts.Errors.SignOutNotAnnounced`); every platform admin at
delivery, the actor included; no setting, mute, summary or webhook. A
future platform act joins the list only if it needs all of these; what the
sign-out also writes to each site's log, and why, is
[ADR 0097](0097-an-instance-wide-sign-out-tells-every-platform-admin-or-does-not-happen-and-tells-each-site-afterwards-naming-no-one.md).

## Amendment (2026-12-16): a shorter security log window

A site's security log retention window (`KilnCMS.CMS.SiteSecurityLog`) now
has the operator's minimum under it (`KILN_SECURITY_LOG_MIN_RETENTION_DAYS`,
[ADR 0018](0018-a-site-may-only-lower-a-deployment-ceiling-refused-on-write-clamped-on-read.md),
"Amendment (2026-12-16)"). A write that shortens the window in force joins
the notices:

- **A site notice, `security_log_retention_lowered`,** with `days` and
  `previous_days` (the windows in force after and before, `0` being
  forever). It goes where every site notice goes: the site's recipients and
  its webhooks subscribed to `security.alerts_silenced`, whose payload gains
  the two keys. Unlike the admin changes, it is sent for an admin's own
  write and for a write with no actor.
- **A platform notice, `site_security_log_retention_lowered`,** with the
  `site_id` as well, when the site has member admins of its own
  (`KilnCMS.Security.Alerts.member_admins?/1`); without them the site notice
  already reaches the platform admins. This is the first platform notice
  about a site act. It names the site, and its mail and bell row link to that
  site's `/editor/security-log` on the site's own console, not the default
  console's.

**Not derived from the event.** Both are written by
`KilnCMS.CMS.Changes.RecordSecurityLogRetentionChange` in the write's
transaction, not by `Alerts.classify/2`. The event,
`security_log_retention_changed`, is skipped when the actor is being erased
or there is no tenant, and the notices must not depend on it. This is a
deliberate exception to "derived from the audit log, never emitted beside
it": the event is still written in the same transaction whenever it can be,
and a notice that cannot be written rolls the write back, event included.

The direction compares the windows in force, so a stored value below the
minimum counts as the minimum, and a reset to the default from a longer
window is a shortening. Lengthening, or saving unchanged, notifies nobody.
