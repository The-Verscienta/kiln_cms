import Config

alias KilnCMS.Config.Env

# A fragment of config/runtime.exs, evaluated by it at the position this
# block always occupied. Evaluation ORDER matters here — see the header of
# config/runtime.exs before moving anything.

# ## Outbound link checking (#474)
#
# When the sweep runs, and who it says it is. Both are safe to leave alone:
# checking is opt-in per site, so an unconfigured deployment makes no outbound
# requests at all. The user-agent is worth setting on a public site — it is what
# an operator on the receiving end reads before deciding whether to block you,
# and a contact URL of your own beats Kiln's.
if cron = System.get_env("KILN_LINK_CHECK_CRON") do
  config :kiln_cms, :link_check_cron, cron
end

# ## Editorial tasks (#501)
#
# When the due-soon/overdue digest email runs. Safe to leave scheduled
# everywhere: with no tasks assigned in any org, the sweep enqueues nothing.
if cron = System.get_env("KILN_TASK_DIGEST_CRON") do
  config :kiln_cms, :task_digest_cron, cron
end

# ## Events: the "what's on" index (#766)
#
# When the occurrence sweep runs. The interval is how stale the listing may be —
# an event that has finished keeps its place until the next run — so shorten it
# on a site whose events turn over during the day, and set `false` (or drive
# `KilnCMS.Events.Sweep.run/0` from your own scheduler) to turn it off.
if cron = System.get_env("KILN_OCCURRENCE_SWEEP_CRON") do
  config :kiln_cms, :occurrence_sweep_cron, cron
end

# When the federation replay nonce store is swept (#967). `false` disables;
# the store is only written when federation is on.
if cron = System.get_env("KILN_FEDERATION_NONCE_SWEEP_CRON") do
  config :kiln_cms, :federation_nonce_sweep_cron, cron
end

# ## Content lifecycles: the freshness sweep (docs/content-lifecycles.md)
#
# When the sweep looks for content that has gone past its review cadence and
# dispatches the `health_overdue` / `health_expired` automation triggers. Safe
# to leave scheduled everywhere: with no review cadences set, it matches nothing
# and dispatches nothing. Daily is the right period — freshness is a cadence
# measured in months, so a reminder that lands at 07:30 rather than 07:31 is the
# same reminder. `false` (or driving `KilnCMS.CMS.HealthSweep.run/0` yourself)
# turns it off.
if cron = System.get_env("KILN_HEALTH_SWEEP_CRON") do
  config :kiln_cms, :health_sweep_cron, cron
end

# ## Security audit log retention (#2241)
#
# When events past each org's retention window are deleted. Daily. `false`
# turns it off (events are then kept until erasure).
if cron = System.get_env("KILN_SECURITY_LOG_PRUNE_CRON") do
  config :kiln_cms, :security_log_prune_cron, cron
end

# How long the instance security log keeps an event (#2541), in days; `0` keeps
# forever. The instance log is about the installation (a canceled backup), so
# no site's own retention setting may decide it. 365 when unset; a value
# outside 0..36500 warns and keeps the default.
with {:ok, days} <- Env.integer_in("KILN_INSTANCE_SECURITY_LOG_RETENTION_DAYS", 0, 36_500) do
  config :kiln_cms, :instance_security_log_retention_days, days
end

# And whether booting queues the one-off backfill that gives pre-existing
# content its first value. On by default because the alternative is an upgrade
# step someone has to remember, and the index is simply empty until they do.
# Deduplicated per recurrence engine per day, a redundant run writes nothing — so the honest
# reason to turn this off is wanting to run `mix kiln.occurrences.backfill`
# yourself, at a time you choose.
#
# `Env.fetch/1` rather than `Env.flag/2`, and that is load-bearing: this file is
# evaluated in EVERY environment and AFTER `config/test.exs`, so a `flag(…,
# true)` default would overwrite the `false` the test config sets — turning the
# suite's application boot back into a committed `oban_jobs` row. Only a
# recognized spelling writes anything here; unset leaves whichever default is
# already configured.
with {:ok, enabled?} <- Env.fetch("KILN_OCCURRENCE_BACKFILL_ON_BOOT") do
  config :kiln_cms, :occurrence_backfill_on_boot, enabled?
end

# ## Oban: rescuing jobs orphaned by a shutdown (#1718)
#
# Minutes a job may stay `executing` before Oban.Lifeline treats its node as
# dead and makes it runnable again. Must exceed the longest legitimate job
# (a backup: 2 h), or a live job runs twice. `false` turns rescuing off.
# Validated in KilnCMS.Application — an unusable value warns and keeps 180.
if rescue_after = System.get_env("KILN_OBAN_RESCUE_AFTER_MINUTES") do
  config :kiln_cms, :oban_rescue_after_minutes, rescue_after
end

if user_agent = System.get_env("KILN_LINK_CHECK_USER_AGENT") do
  config :kiln_cms, KilnCMS.Links.External, user_agent: user_agent
end

# ## Backups: the last-good marker (#2554)
#
# When the app brings `kiln-<stamp>.good` in step with the newest verified
# backup, for host-cron backups (`scripts/backup.sh prune` keeps that one).
# Every 15 minutes by default; `false` turns it off.
if cron = System.get_env("KILN_BACKUP_MARKER_SYNC_CRON") do
  config :kiln_cms, :backup_marker_sync_cron, cron
end

# ## Backups: in-app schedules (part of #2219)
#
# When the app checks its backup schedules (`KilnCMS.Backups.Scheduler`).
# Every minute by default; `false` turns them off, and then no schedule runs.
# Read in every environment.
if cron = System.get_env("KILN_BACKUP_SCHEDULER_CRON") do
  config :kiln_cms, :backup_scheduler_cron, cron
end

# ## Published crawler IP ranges (#2586)
#
# When one node fetches the search engines' published crawler IP range lists.
# Every 6 hours by default. `false` stops every automatic fetch, including the
# one a node queues at boot or every 10 minutes while a list is stale: nothing
# fetches unless the operator queues the job, and the lists go stale within a
# day. KILN_CRAWLER_RANGES=false turns the lists off.
if cron = System.get_env("KILN_CRAWLER_RANGES_CRON") do
  config :kiln_cms, :crawler_ranges_cron, cron
end

# ## Private job arguments (#2992)
#
# When finished form-mail and automation jobs that still hold a submission or
# a document snapshot have it dropped (`KilnCMS.Jobs.PrivateArgsScrub`).
# Daily by default; `false` turns the schedule off (the boot run is
# `:private_args_scrub_on_boot`).
if cron = System.get_env("KILN_PRIVATE_ARGS_SCRUB_CRON") do
  config :kiln_cms, :private_args_scrub_cron, cron
end

# ## Form entry retention (#2265)
#
# When form entries past their form's retention (or the site default) are
# deleted (`KilnCMS.Forms.RetentionWorker`). Daily by default; `false` turns it
# off, and entries are then kept until it is turned back on.
if cron = System.get_env("KILN_FORM_RETENTION_CRON") do
  config :kiln_cms, :form_retention_cron, cron
end

# ## Backups: holds before an editor operation (#2228)
#
# When the app sweeps the backups held before Empty trash and deleting a form
# (`KilnCMS.Backups.OperationHoldSweepWorker`). Every 5 minutes by default;
# `false` turns it off.
if cron = System.get_env("KILN_BACKUP_HOLD_SWEEP_CRON") do
  config :kiln_cms, :backup_hold_sweep_cron, cron
end

# ## IndexNow sweep (#2257)
#
# When to queue a flush for each site with IndexNow URLs still waiting (after a
# failure's backoff, past the 10,000-URL cap). Every 10 minutes by default;
# `false` turns it off, and URLs then go only with the next publish's flush.
if cron = System.get_env("KILN_INDEXNOW_SWEEP_CRON") do
  config :kiln_cms, :index_now_sweep_cron, cron
end

# ## Billing: recorded webhook event retention (#3303)
#
# When settled payment-provider webhook events past their retention are deleted
# (`KilnCMS.Billing.WebhookEventPurgeWorker`). Daily by default; `false` turns it
# off, and events (which carry customer emails and names) are then kept forever.
if cron = System.get_env("KILN_BILLING_WEBHOOK_PURGE_CRON") do
  config :kiln_cms, :billing_webhook_purge_cron, cron
end

# ## Billing: membership reconcile (#3304)
#
# When paid memberships whose provider events were lost are checked against the
# payment provider (`KilnCMS.Billing.ReconcileWorker`). Hourly by default; a
# no-op until billing is configured. `false` turns it off.
if cron = System.get_env("KILN_BILLING_RECONCILE_CRON") do
  config :kiln_cms, :billing_reconcile_cron, cron
end

# How long a settled webhook event is kept, in days. 30 when unset. At least 7,
# so the dedupe record outlives the provider's own retry window (3 days for
# Stripe); a value outside 7..36500 warns and keeps the default.
with {:ok, days} <- Env.integer_in("KILN_BILLING_WEBHOOK_EVENT_RETENTION_DAYS", 7, 36_500) do
  config :kiln_cms, :billing_webhook_event_retention_days, days
end

# ## Security log retention floor
#
# The fewest days a site's security log keeps an event: a site may choose `0`
# (forever) or any window at least this long, and the prune never deletes an
# event younger than it, whatever a site's stored setting says. Only the
# operator can lower it; no site setting and no console page can. 90 when
# unset; a value outside 1..36500 warns and keeps the default. It does not
# bind `KILN_INSTANCE_SECURITY_LOG_RETENTION_DAYS`, which is the operator's
# own.
with {:ok, days} <- Env.integer_in("KILN_SECURITY_LOG_MIN_RETENTION_DAYS", 1, 36_500) do
  config :kiln_cms, :security_log_min_retention_days, days
end

# ## Registration expiry (#2515)
#
# When registrations still unconfirmed after a site's
# `expire_unconfirmed_after_days` are turned away
# (`KilnCMS.Accounts.Registrations.ExpiryWorker`). Daily by default; `false`
# turns it off, and such registrations then wait until an admin rejects them.
if cron = System.get_env("KILN_REGISTRATION_EXPIRY_CRON") do
  config :kiln_cms, :registration_expiry_cron, cron
end

# ## Read-back sweep (#3951)
#
# When to pick up read-back checks nobody is looking after
# (`KilnCMS.Readback.SweepWorker`). Every 10 minutes by default; `false` turns
# it off, and such a check then stays open.
if cron = System.get_env("KILN_READBACK_SWEEP_CRON") do
  config :kiln_cms, :readback_sweep_cron, cron
end

# ## Media derivation left outstanding (#3295)
#
# When media items whose poster, duration or variants could not be derived
# during a storage outage are asked for again
# (`KilnCMS.Media.DeriveSweepWorker`). Hourly by default; `false` turns it off,
# and such an item then waits for an operator.
if cron = System.get_env("KILN_MEDIA_DERIVE_SWEEP_CRON") do
  config :kiln_cms, :media_derive_sweep_cron, cron
end

# ## Files attached to form entries (part of #2263)
#
# When files whose form entry is gone, and uploads that never became an entry,
# are deleted (`KilnCMS.Forms.FileSweepWorker`). Hourly by default; `false`
# turns it off. A deletion still queues the job for its own files.
if cron = System.get_env("KILN_FORM_FILE_SWEEP_CRON") do
  config :kiln_cms, :form_file_sweep_cron, cron
end

# ## Block event retention
#
# At the end of the file: docs/environment-variables.md links to lines here,
# and an insertion above shifts every anchor below it.
#
# When a document's block events (`document_events`) below its newest snapshot
# older than the retention window are deleted (`KilnCMS.History.PruneWorker`).
# Daily by default; `false` turns it off, and every event is then kept.
if cron = System.get_env("KILN_DOCUMENT_EVENT_PRUNE_CRON") do
  config :kiln_cms, :document_event_prune_cron, cron
end

# The window, in days. 90 when unset; `0` keeps every event forever. A value
# outside 0..36500 warns and keeps the default.
with {:ok, days} <- Env.integer_in("KILN_DOCUMENT_EVENT_RETENTION_DAYS", 0, 36_500) do
  config :kiln_cms, :document_event_retention_days, days
end

# ## Admin allowlists that lapse unconfirmed (#3941)
#
# When a changed admin allowlist nobody confirmed within its 10 minutes is
# recorded as lapsed in the site's security log
# (`KilnCMS.Security.AdminAllowlistLapseWorker`). Every 5 minutes by default;
# `false` turns it off, and a lapse is then recorded only when the list is
# next saved.
if cron = System.get_env("KILN_ADMIN_ALLOWLIST_LAPSE_CRON") do
  config :kiln_cms, :admin_allowlist_lapse_cron, cron
end
