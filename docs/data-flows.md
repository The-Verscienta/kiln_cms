# Data flows, retention & privacy (operator guide)

This document answers the question an operator or DPO needs for a Data Protection
Impact Assessment / DPA: **what personal data does KilnCMS hold, where does it go,
how long is it kept, and how do we satisfy an access or erasure request?**

It is the operator-facing companion to the June 2026 privacy audit (epic #211).
Where a control is configurable, the config key is given so you can tighten it for
your deployment.

## TL;DR

- KilnCMS is **privacy-first by default**: HTML is delivered by the LiveView app
  itself, so there is **no third-party analytics, ad, or tag-manager script** on
  any page. Content analytics are aggregate counters only — no IP, user-agent, or
  cookie is recorded for visitors. Two narrow exceptions, neither of which
  happens on an ordinary page view: a visitor who types a passphrase into a
  locked page gets an unlock cookie carrying no identifier (see
  *Transport & at-rest notes* below), and
  [sticky A/B assignment](#sticky-assignment-cookie-984) is an opt-in that is off
  unless you turn it on. Cookies set for people who sign in (the session,
  remember-me and known-device cookies) are not visitor cookies: each is set
  only after a completed sign-in, and is listed under
  *Transport & at-rest notes*.
- Most of the personal data we store is **account data** (email, optional
  display name, RBAC role, notification preferences) and **auth tokens**. Some
  is about people who have no account: newsletter subscribers, form
  submissions, addresses on the mail suppression lists, fediverse followers,
  and what the webhook and federation delivery logs and queued jobs carry.
  [What personal data we store](#what-personal-data-we-store) lists each, with
  its retention and what erasure does to it.
- Data only leaves the system through integrations you explicitly enable
  (webhooks, optional Meilisearch/S3), through transactional email, or through
  the few checks that are on by default (see
  [Optional subprocessors](#optional-subprocessors)). Two of those send
  something derived from people: crawler verification asks the node's DNS
  resolver about the address of a client claiming to be a search engine
  (`KILN_CRAWLER_VERIFICATION=false` turns it off), and the breached-password
  check sends Have I Been Pwned five characters of the hash of a password
  being set, or of an administrator's password at sign-in where a site asks
  for that, never the password (`BREACHED_PASSWORD_CHECK=false` turns it
  off). One runs on a schedule: crawler verification fetches Google's,
  Bing's, Apple's and DuckDuckGo's published crawler IP lists every 6 hours,
  sending nothing about the instance or its visitors
  (`KILN_CRAWLER_RANGES=false` turns it off).
- Most retention is bounded and automated: expired auth tokens, recorded
  search queries, trashed content, spam form submissions and the delivery logs
  are purged on a schedule. Some data is kept until an admin removes it: form
  submissions not marked spam (unless the form or site sets a retention),
  newsletter subscribers and the suppression lists (see *Retention & automated purge* below).

## What personal data we store

| Data | Where | Personal? | Notes |
|------|-------|-----------|-------|
| Account email | `users` | Yes | Login identity; also the email recipient for workflow mail. |
| Display name | `users.name` | Yes (optional) | Shown to other editors (presence) and as the JSON-LD author byline. Blank by default. |
| RBAC role | `users.role` | No | `:admin` / `:editor` / `:viewer`. |
| Notification preferences | `users.notify_on_*` | No | Per-user opt-out (issue #46): review requested, published, returned to draft, comments, new registrations (`notify_on_registration`, #2251, offered to site admins), site security alert email (`notify_on_security_alert`, #2245, offered to site member admins; only the account holder can change it), webhook failure email, which includes the one about a withdrawn page that was still shown (`notify_on_webhook_failure`, offered to the same admins as new registrations), and backup report email (`notify_on_backup`, #2229: `failures`, `every_run` or `off`, offered to platform admins; only the account holder can change it). All are included in the self-export and reset to their defaults by erasure (on, and `failures` for backup reports). |
| In-app notifications | `notifications` | Yes | One row per recipient (#1320): event, content title, a comment excerpt, and the acting user's display name (`actor_name`) plus `actor_id`. Readable only by the recipient — no admin bypass. Deleted when the recipient is erased (#2514); `actor_name`/`actor_id` nulled when the *actor* is erased. No retention purge yet. A "registrations waiting" row (#2251) is titled with the site's name and carries no applicant data: no address, name, excerpt or actor. A security alert or notice row (#2245) is titled with the site's name and has no actor; its excerpt names what happened and, for an alert, the client's network (`/24`, `/48`), or the full IP address when the site opted in. Its `details` map holds the same facts as the excerpt (phase, kind, change, count, that address, the event type) so the inbox can say it in the reader's language. A still-shown notice (#3980) has the withdrawn item's title, or its slug or id, and no actor; its `details` map holds the read-back check's id, the endpoint's masked URL and the time of the look. Its email leaves the title out. A blocked-address alert names no address: its excerpt and `details` carry the block rule that matched, masked the same way. |
| Auth tokens | `tokens` | Pseudonymous | jti, subject (`user?id=<uuid>`), purpose, expiry; for a session, browser and OS family, last use and the site it signed in on; for a revoked one, why. See [Auth tokens](#auth-token-retention-218). |
| Audit / version history | `document_events`, AshPaperTrail versions | Pseudonymous | Carries `actor_id`. See [Audit trail vs erasure](#audit-trail-vs-user-erasure-219). |
| Security log | `security_events` | Yes | Admin-only audit log (#2241): the acting user's id and an **email snapshot** (known accounts only), the target, the **raw IP address** and **user agent** of the request, and a short allowlisted metadata map with no secrets. Kept 365 days by default (per-site setting, `0` keeps forever; then raw IPs are kept indefinitely). Any other window is at least the operator's minimum, `KILN_SECURITY_LOG_MIN_RETENTION_DAYS` (90 days unless changed), which no site setting lowers. Scrubbed on erasure, purged on retention and by the staging scrub. A request refused by the site's block list (`ip_block_refused`, #2245) is the exception: it records the rule and surface only, with no IP address or user agent. See [Security log](security-events.md). |
| Instance security log | `instance_security_events` | Yes | Platform-admin-only audit log of events about the installation rather than a site (#2541; today `backup_canceled`): the same columns as the site log (acting user's id and **email snapshot**, target, **raw IP address**, **user agent**, allowlisted metadata), with no site. Kept 365 days by default (`KILN_INSTANCE_SECURITY_LOG_RETENTION_DAYS`, `0` keeps forever). Scrubbed on erasure, purged on retention and by the staging scrub. See [The instance log](security-events.md#the-instance-log). |
| Backup history | `backup_runs` | Possibly | One row per backup (#2217): its stamp, trigger, status, files and a step log. The log and error of a backup a platform admin canceled say "Canceled by a platform admin"; who canceled is in the instance security log (`backup_canceled`) only ([#3029](https://github.com/The-Verscienta/kiln_cms/issues/3029)). A run canceled before #3029 shipped still names that admin by email in its log, and erasure does not rewrite it (see [What erasure does not reach](#what-erasure-does-not-reach)). Platform-admin only. Purged by the staging scrub. See [Backups](backups.md). |
| Security alert queue | `security_alert_dispatches` | Pseudonymous (transient) | One row per security alert window or silencing notice (#2245), or platform notice (#2811, filed under the default site): the site, the alert kind, the window, the id of the security event that raised it, delivery stamps, and for a notice what changed, the kinds, the webhook endpoint's id and the acting user's id. Never an address, email, URL or token. Deleted by an hourly prune a day after its window ends, and by the staging scrub. Not touched by erasure: it holds ids only and is gone within a day. See [Security alerts](security-alerts.md). |
| Security alert settings | `site_security_alerts` | No | Per site (#2245): the alert kinds turned off, whether admins get the bell and email, whether alerts show full IP addresses. |
| Platform security alert settings | `platform_security_alerts` | No | One row for the installation (#2245): the platform alert kinds a platform admin turned off (today only `api_key_rate_limited` can be). No person, address or key. Each save is recorded in the instance security log (`platform_alerts_changed`), and a save that turns a kind off writes a platform notice to the security alert queue, which holds the acting user's id (#2811). |
| Two-step sign-in requirement | `site_second_factor_policy` | No | Per site (#2247): who must hold a second factor (`required_for`: off, administrators, editors and administrators, or everyone), the grace period in days, when each role became covered and when the row last changed. No person, address or factor. Each save is recorded in the site's security log (`second_factor_policy_changed`). Written from `/editor/two-factor`. |
| Account creation time | `users.inserted_at` | Pseudonymous | When the account was created (#2247), the earliest a required second factor's grace period can start. Accounts that existed before the column was added carry the time of that migration. Also decides whether a workflow or task mail job queued by a release before #3019 may reach the account holding its address: only one that existed when the job was queued. Not shown anywhere and not exposed by any API. |
| Verified API keys | **memory only**, on each node | Pseudonymous (transient) | The SHA-256 of each API key that authenticated on the node recently, with the key's id and when the entry was written (an entry lasts 5 minutes and is rewritten at most every 2.5 minutes while the key is in use) (#2245, `KilnCMS.Security.ApiKeyTrip`), so a rate-limit refusal can tell a real key from a forged one without a database read. Never the key itself, a user or an address. At most 10,000 entries; swept every minute, gone on restart, never shared between nodes or written to disk. |
| API key last use | `api_keys.last_used_at` | Pseudonymous | When each API key last authenticated a request (#2523), written at most once an hour per key. Shown to admins in the **Last used** column and read by the security posture's API keys check. No address, user agent or surface. Kept with the key: erasure revokes the owner's keys but keeps the rows, this time included. Not exposed by any API. |
| API key networks | `api_keys.allowed_cidrs` | Possibly | The addresses and ranges a key may be used from (#2494), typed by the platform admin who created it; empty for a key that works from anywhere. Usually a server's, but one can be a person's home address. Shown to platform admins on `/editor/api-keys`. Kept with the key, revoked or not. Not exposed by any API; the security log records only how many there are. |
| Admin allowlist | `site_admin_allowlist` | Possibly | Per site (#2248): the addresses and ranges the console and sign-in may be reached from, typed by an admin, and for up to 10 minutes a changed list waiting for confirmation (#2494; one that lapses is cleared by a sweep within about 5 minutes, #3941, or stays in the row, unused, while that sweep is turned off). Often the admins' own office or home addresses. Read by the site's admins at `/editor/admin-allowlist`. Not exposed by any API; the security log records counts, never the entries. |
| API key last-use gate | **memory only**, on each node | Pseudonymous (transient) | Each recently used API key's id and when its last use was written on this node (#2523, `KilnCMS.Accounts.ApiKeyUse`), so the database is written at most once an hour per key. Never the key, a user or an address. At most 10,000 entries; swept every 10 minutes, gone on restart, never shared between nodes or written to disk. |
| Site invitations | `invitations` | Yes | One row per address an admin invited to a site (#2135; a site admin to their own site since #2451): the **email address**, the site, the tier and custom role, who sent it, when it expires and how often it was sent, and the SHA-256 of the link's token (never the token). The person may have no account. Removed when the invitation is accepted or revoked; otherwise usable for 7 days and deleted by the daily prune 30 days after that, so an address is kept at most about 37 days. Not touched by erasure (see below); deleted by the staging scrub. |
| Recorded search queries | `search_queries` | Possibly | Query text only — **no** actor/IP. See *Search query retention (#213) + disclosure (#220)* below. |
| Web Push subscriptions | `push_subscriptions` | Yes | One row per browser a user turned push notifications on in: the push service endpoint and its keys, a coarse browser label, and which VAPID key it was made against. The push service (Google, Mozilla or Apple) sees the endpoint, the sending server and the time of each push, never its text; [`KILN_PUSH_PAYLOAD`](environment-variables.md#web-push-notifications-628) decides how much the encrypted text says. Deleted on erasure (#2514) and by the staging scrub. |
| Saved views | `saved_views` | Pseudonymous | A named content-list filter and its owner's id. A private view is deleted on erasure (#2514); a shared one is the team's and stays, pointing at the anonymized account. |
| Consumer audiences | `users.audiences`, `org_memberships.audiences` | No | Which gated content a reader may see. Granted by an admin or by an active paid membership. Cleared on erasure, on the account and on each site membership row that still held any (#2774). The membership rows themselves are kept and demoted in place, not deleted; see [ADR 0076](decisions/0076-an-erased-accounts-site-memberships-are-kept-and-demoted-in-place-not-deleted.md). |
| Paid memberships | `billing_memberships` | Pseudonymous | Status, period end, the payment provider's customer/subscription ids, and when the hourly reconcile last checked the row and with what result (#3878). See [Paid memberships](memberships.md). |
| Newsletter subscribers | `newsletter_subscribers`, `newsletter_segment_memberships` | Yes | One row per address on a site's list: the **email address**, an optional name, the opt-in status and when it was confirmed or unsubscribed, the tokens behind the confirm and unsubscribe links, and the segments it is on. A paying member's row is linked to their account (`user_id`) by the billing sync. Linked rows are in the account's self-export (without the tokens) and are deleted, with their segment memberships, when the account is erased (#2991). A row at the same address that was never linked is not the account's and stays. No retention purge: an unsubscribed row is kept, with its status, so the address is not mailed again, and a pending row that was never confirmed is kept too. A site admin deletes a row on **Newsletter** (`/editor/newsletter`). Purged by the staging scrub. See [Newsletter](newsletter.md#when-a-member-account-is-erased). |
| Form submissions | `form_submissions` | Yes | One row per accepted submission: what the visitor typed (`data`, keyed by field name, so whatever the form asked for, names and addresses included), the page's locale, the moderation status and spam score, the human-verification outcome and when it arrived. Since #3843 each row also keeps `limit_email`, the **email address** its first filled email field held, trimmed and lowercased, which **Maximum entries per email address** counts by and which the automatic reply is checked against before it is sent; it is stored whether or not the form has that limit, is not shown on the **Entries** tab, in the CSV export or in the API, and goes with the row. No IP address or user agent: rate limiting uses the IP in memory only. A submission with status spam is deleted 30 days after it arrived (nightly, see the retention table below). Every submission, spam included, is also deleted once its form's retention has passed (#2265): the form's own setting, else the site's default on **Forms → Form settings**, else never; by default neither is set, so new and reviewed submissions are kept until an admin deletes them (**Delete submission** on the form's **Entries** tab) or deletes the form, which deletes its submissions. An admin can also delete every submission on the site that holds an email address, for an erasure request (**Erase a visitor's entries** on **Form settings**); that doesn't reach mail already sent, webhook deliveries already made or exports already downloaded. Both record a `form_entries_deleted` security event with a count, never the data or the address. Copies leave in the staff notification (unless the form mails only a link, #3826), in the answers an autoresponder's text names, and in the webhook delivery log of an endpoint subscribed to `form.submitted`. Not touched by account erasure: a submission is not linked to an account. Purged by the staging scrub. See [Forms](forms.md#spam-moderation-477). |
| Files attached to form submissions | `form_files`, and the files themselves in private storage | Yes | What a visitor sends through a **File upload** field on a public HTML form (#2263, [Take a file on a form](forms.md#take-a-file-on-a-form)); the JSON API takes no file. One file per field, up to 5 MB, and 8 MB for one submission. One row per file: the form, the submission and the field it belongs to, the **file name the visitor gave** (cleaned), its type, size and SHA-256, its key in the store, and when it was scanned, stored and attached. The submission's `data` holds the same cleaned file name under the field's name, and that name, never the file, is what the notification email, the `form.submitted` webhook and the entries CSV carry. The file is in private storage (the operator's, or the site's own), under a random name that begins with `form-`. EXIF, GPS and other metadata is removed from images and PDFs before a file is stored; author and company names inside Word, Excel and PowerPoint files are **not**. Only site admins can read the row or download the file, and each download records a `form_file_downloaded` security event with ids, never the file name. A file is deleted with its submission, however that is deleted: see the retention table below. The rows are purged by the staging scrub. |
| Mail suppression lists | `suppressed_recipients`, `site_suppressed_recipients` | Yes | One row per address a relay hard-bounced: the **email address**, the bounce reason with addresses redacted, and when it last failed; a site's list also names the site. The instance list (the operator's relay) stops the address for every site and for account mail; a site's list (its own relay) stops only that site's mail. Consulted when mail is queued through the mail pipeline (account mail and site mail), and when it is sent by the newsletter worker, by workflow and task mail (#3036), and by form notifications, form autoresponders and automation email (#3051). A job whose recipient is listed completes without sending. No retention: a row stays until an admin removes it, on `/editor/mail` for the instance list or on the site's `/editor/site-mail`. Erasing an account deletes the rows for the address it held, on both lists and every site, matched case-insensitively (#3036; step 17 of erasure under [Subject-rights workflows](#subject-rights-workflows)). An account erased before that release keeps its rows, which an admin removes by hand. Purged by the staging scrub. |
| Fediverse followers | `federation_followers` | Yes | One row per remote account following a site (#491): its actor URI, its inbox and shared inbox URIs, when it followed and its delivery counters. An actor URI names a person on another server. Removed when that account sends `Undo{Follow}`, when an admin blocks it or its instance, and after 12 deliveries to it fail in a row; at most 50,000 per site. Published only as a count (`GET /actor/followers`). Not touched by erasure: a follower is not an account here. Purged by the staging scrub. The block list (`federation_blocks`: an actor URI or a host, and a reason) is moderation data and is kept by the scrub. See [ActivityPub federation](federation.md#delivery). |
| Fediverse delivery log | `federation_deliveries` | Pseudonymous | One row per activity per distinct inbox (#2753; followers on an instance with a shared inbox share one row): the inbox URI, the follower it was for when only one follower used that inbox, the activity as sent (published content), the document's id, the state, the attempts and the last error. Deleted 30 days after it was written (fixed). Not touched by erasure. Purged by the staging scrub. |
| Webhook delivery log | `webhook_deliveries` | Yes | One row per delivery: the event, a snapshot of the endpoint URL, masked to its host and last four characters (#2794), and the **payload as sent** (a test ping's own `endpoint_url` is masked here too), which for `form.submitted` is the submission, for `membership.*` the member's email address and user id, and for `security.*` user ids and an IP network or address (see [Webhooks](#webhooks-opt-in-per-endpoint)). Deleted 30 days after it was written; the window is `config :kiln_cms, :webhooks, delivery_retention_days:`, read at compile time, so changing it needs a rebuild. A failed retraction (#1926) is kept, and its payload is cut to the document's identity at the same age. After a rollback, a row whose status only the newer release knows is kept, payload included, until a release that knows the status runs again (#3508). No row can be deleted before then ([#2994](https://github.com/The-Verscienta/kiln_cms/issues/2994)), and erasure does not rewrite the log. Purged by the staging scrub. |
| Read-back checks | `readback_checks`, `readback_targets` | No | What a consumer's page showed Kiln after a webhook (#3951). A target is the page address template an admin approved. A check has the document's id and type, the page's address (with its slug), the revision expected, and for each look the time, the HTTP status, a reason from a fixed list and the revision shown. Never the page's content, a header or a visitor. Admin-only; no person can write a check. See [Read-back checks](#read-back-checks-opt-in-per-page-address). |
| Queued jobs | `oban_jobs` | Yes (transient) | A background job's args, mostly ids. Account mail (sign-in links, password resets, second-factor and security notices, registration mail) carries the recipient's address in the clear, the id of the account it is for, and the message sealed until the job finishes. Form mail and workflow and task mail queued by this release carry ids only; jobs queued by a release before 1.11 can carry the form data, or the address, title, actor name and excerpt or note (no longer read: cancelled, #3445, #3888), and account mail that names no account (cancelled when it runs, #3045). Automation jobs carry the event's document, sealed. Oban's Pruner deletes a row 7 days after the job finishes. Private keys are dropped when the job finishes and by a daily scrub, and erasure withholds the account's mail still waiting to run (its address and message removed) and strips the address from finished mail jobs. Purged by the staging scrub. See [Job args retention](#job-args-retention). |
| Entitlement audit trail | `billing_membership_events` | Pseudonymous | Status transitions and the audience delta, with the causing provider event id (none for a transition the hourly reconcile applied, whose `metadata` says `{"source": "reconcile"}`, #3304). `actor_id` nulled on erasure. |
| Recorded payment webhooks | `billing_webhook_events` | Yes (transient) | The provider's full event payload, which can carry a customer email, name and amounts. A settled event (`processed` or `ignored`) is deleted 30 days after it was received (`KILN_BILLING_WEBHOOK_EVENT_RETENTION_DAYS`, at least 7; daily, `KILN_BILLING_WEBHOOK_PURGE_CRON`, #3303). An unsettled or given-up event is kept until an operator resolves it. Also deleted by the staging scrub. |
| Idempotency keys | `idempotent_requests` | Pseudonymous (transient) | One row per `Idempotency-Key` a caller used on a write ([api.md](api.md)), holding the key, the acting user's id, a hash of the request and **the response that was sent** — so it carries whatever that response did. Pruned hourly, 24-hour lifetime. Purged by the staging scrub. |
| Rate-limit and sign-in counters | `throttle_counters` | Pseudonymous (transient) | One row per budget, key and fixed window (#1619): the bucket (`signin`, `2fa`, a mail budget, `ip:auth`, a scanner-guard or alert counter, …), an HMAC-SHA256 of the key under a key derived from `SECRET_KEY_BASE` (#3501, `KilnCMS.Keys.ClientDigest`), the window, a count and when the row lapses. A key is a client address or network, a site and an address, or a SHA-256 of either a lowercased email address someone typed at a credential form (whether or not an account holds it) or an account's id (the second-factor budgets and alerts), or that email digest with the client address or IPv6 `/64` it was typed from (the API sign-in's per-client count, 1.17). Never an address, email or user id in the clear, and no column references an account. The secret is not in the database, so a dump or backup alone names nobody; anyone who also holds the secret can test a guessed address, email or account id against a row. A row lapses when its window closes (one minute to six hours), or for a failed-sign-in tally an hour after that, and a prune every five minutes deletes it. No action reads it, admin included, and no API exposes it. Not touched by erasure: it is not linked to an account and is gone within hours. Rotating `SECRET_KEY_BASE` orphans every row, which then lapses. Purged by the staging scrub. See [the threat model](threat-model.md), residual 10. |
| Crawler first sightings | `crawler_sightings` | Pseudonymous (transient) | With the smart 404 guard on (`KILN_SCANNER_BLOCKING`), one row per client that claimed to be DuckDuckBot from outside DuckDuckGo's published list (#2852): an HMAC-SHA256 of the client's IP address (an IPv4 address, or an IPv6 `/64`) under a key derived from `SECRET_KEY_BASE` (#3501, `KilnCMS.Keys.ClientDigest`), the same HMAC of the client's network (an IPv4 `/16` or an IPv6 `/48`, `network_hash`, #3504), which caps how many live rows one network can create per engine (a row written before #3504 has none), the engine, when the guard first saw it miss and when the row lapses. Never the address or network in the clear, a user agent, a path or a site. The secret is not in the database, so a dump or backup alone names nobody; anyone who also holds the secret can test a guessed address against a row, so treat a row as the address it stands for while it lives. Lapses 48 hours after the client's last miss; an hourly prune deletes it. No action reads it and no API exposes it. Not touched by erasure: it is not linked to an account. Purged by the staging scrub. |
| Aggregate view counts | `content_views` | No | One upserting counter per content item — no visitor data. |
| Daily view buckets | `content_view_days` | No | One counter per content item per UTC day, for 7d/30d trends — no visitor data. Purged on retention (below). |
| Daily referrer buckets | `referrer_days` | No | One counter per content item per coarse source category (`direct`/`internal`/`search`/`social`/`other`) per UTC day — never a raw referrer URL or host. Off by default (`KILN_ANALYTICS_REFERRERS`, #619); turning it back off stops new writes but does not clear rows already recorded — those still age out on the retention purge (below). The export prints one breakdown per content item per day: a count below `KILN_ANALYTICS_LOW_COUNT_THRESHOLD` (default 5) as `"< n"`, a second category beside it as hidden, and the whole breakdown hidden when a reader who knows the rule could still work out the counts, so on the lowest-traffic items and days every category reads hidden. Every wider figure, on the dashboard or anywhere else, is derived from those per-day figures: their sum when every day shows the category as a number, and hidden otherwise ([#2989](https://github.com/The-Verscienta/kiln_cms/issues/2989)). A figure built only from what the per-day rows already show can't be subtracted from them, or from another such figure, to recover a suppressed count. Only completed UTC days are published, so today's arrivals appear tomorrow and nobody can read a day twice as it fills. How the suppression rule was found and what it is judged against is [ADR 0075](decisions/0075-a-referrer-suppression-rule-is-found-by-enumeration-and-judged-per-breakdown-against-a-reader-who-knows-it.md); why wider figures are derived is [ADR 0080](decisions/0080-a-referrer-figure-wider-than-one-item-day-is-derived-from-the-per-day-displays-and-only-completed-days-are-published.md). See [environment-variables.md](environment-variables.md#referrer-attribution-619). |
| Recorded 404 paths | `missed_paths` | Possibly | The unresolvable request path and its hit count — **no** IP, user agent, referrer, or actor. A path can still be incidentally identifying (`/invoices/jane-doe`), so rows are purged on retention (below). Vulnerability probing is filtered out before anything is written, and the table is hard-capped per site. See [404 capture](#404-capture-472). |
| Funnel definitions | `funnels`, `funnel_steps` | No | Admin-authored ordered list of content items (landing → pricing → signup, #621). No visitor data, no counter table — step traffic is derived from `content_view_days` at read time. Not on a retention purge; kept until an admin deletes the funnel. |
| Daily experiment buckets | `content_experiment_variant_days` | No | Impression and conversion counters per variant per UTC day (#499) — no visitor data. |
| Sticky assignment bucket | **visitor's browser only** | No (see below) | **Off by default.** When enabled, a `_kiln_ab` cookie holding one integer in `0..99` — a bucket, not an identifier. Nothing server-side is keyed by it and no row is written. See [Sticky assignment](#sticky-assignment-cookie-984). |
| A/B exposure | **visitor's browser only** | Weakly (see below) | **Off by default**, and only for a goal that converts on a *later* page (`content_view`, `funnel_completion`). A `_kiln_ab_x` cookie holding up to 4 variant ids — which arm the visitor was shown — each removed the moment it converts. The one part of this feature with a real, if small, identifying edge; see [Sticky assignment](#sticky-assignment-cookie-984). |

## What data leaves the system

### Webhooks (opt-in, per endpoint)

When configured, a `WebhookEndpoint` receives the **full `ContentSerializer`
payload** (title, slug, blocks, SEO fields, state, audience, locked) on
publish/update.
Requests are HMAC-signed and SSRF-guarded (see `KilnCMS.SafeURL`).

**Audience-gated and passphrase-locked content is included**, with the full block
tree, and the payload marks both gates — `audience` and a derived `locked`
boolean — so a subscriber can filter (#1014). A webhook endpoint is somewhere you
deliberately send content — HMAC-signed, SSRF-guarded — unlike the
anonymously-queryable Meilisearch index, so this is not treated as a leak. But if
your sink feeds a public surface the filtering is yours to do, and it takes both
fields: a document published openly and locked afterwards still reads
`"audience": "public"`.

- **Deletions reach the receiver too:** `<type>.archived`, `<type>.deleted`
  and `<type>.restored` are on by default and carry only the document's
  identity (`id`, `slug`, `locale`, `state`, `updated_at`), so a mirror can
  drop what the site dropped. The opt-in `<type>.created` carries a new
  draft's full body.
**Personal data in non-content events.** `form.submitted` carries the
submitted fields, and `membership.activated` / `membership.canceled` carry the
member's **email** and user id — only to endpoints an admin subscribed to those
events (they are opt-in). The opt-in `security.*` events (#2245) carry the
acting and target user ids of a security log event, its metadata, and its IP
address cut to the network (`/24`, `/48`), or in full when the site turned on
**Show the full IP address in alerts**; never an email address or user agent
([Security alerts](security-alerts.md#payload)). Each delivered payload is kept in the delivery log
for its retention window (30 days by default) so it can be redelivered; GDPR
erasure does not rewrite that log. See
[Paid memberships](memberships.md#webhook-events).

A **Slack-format endpoint** (#2245) receives only `security.*` events, as a
chat message: the alert's headline, the site's name, the time, the address as
above and a link to the console, without user ids, delivery ids or endpoint
ids; its test ping says only "KilnCMS webhook test for" the site. The message
goes to the chat tool's incoming-webhook URL (Slack, or a Slack-compatible
Mattermost, Rocket.Chat or Discord `/slack` endpoint) and lands in that
workspace, under that tool's retention, not Kiln's. Link previews are turned
off in the message, so the chat tool is not asked to fetch the console
link.

An endpoint's URL is stored encrypted, in `webhook_endpoints.url_encrypted`,
under a key derived from `SECRET_KEY_BASE` (#2794). Each delivery row's
`endpoint_url`, and the `endpoint_url` in a test ping's stored payload, hold
only the masked form. The console, the governance trail and its exports,
notices and logs show the same masked form
([Webhooks](webhooks.md#see-or-change-an-endpoint-url)).

Two places can still hold full URLs. The older plaintext column,
`webhook_endpoints.url`, is emptied by a job that runs about ten minutes after
the first boot of the release that encrypts them. A database backup or dump
taken before that still holds every endpoint's URL in full, and one taken before
the upgrade's migrations, as the boot's own backup is, also those in the
delivery log
([which backups](backups.md#webhook-urls-in-backups-and-after-a-restore)). If one of those may have been read, get a new URL from the
provider and save it on the endpoint.

- **Disable:** delete the webhook endpoint(s) in `/editor/webhooks` (admin only).
  No endpoints configured ⇒ nothing is sent.

### Read-back checks (opt-in, per page address)

When an admin approves a page address under an endpoint's **Page checks**, Kiln
requests that public page after each webhook the endpoint answers, to see
whether the change is there
([how it works](webhooks.md#check-that-the-page-really-changed)). The host sees
the server's IP address, the user agent `KilnCMS-ReadBack` and the page's
address, which holds the document's slug or id and its locale. **No content, personal
data, cookie or credential is sent.** The request is a plain `GET`, made for up
to 11 looks per change over about two hours, through the same SSRF guard as webhooks.

Kiln keeps the result, never the page's content: see *Read-back checks* under
[What personal data we store](#what-personal-data-we-store) and
*Retention & automated purge*. Members-only and passphrase-locked
documents are not checked.

- **Disable:** press **Switch off** or **Remove** on the address in
  `/editor/webhooks` (admin only). No address approved ⇒ nothing is requested.

### Form redirects (opt-in, per form)

A form can send visitors to another site after they submit it (#2264), but
only to one that the site's admins listed. **Kiln sends that site nothing.** The visitor's browser makes the
request, without a referrer, and Kiln adds no answers or entry ID to the
address. The other site can still see what it normally sees on a visit, such
as the visitor's IP address, and the address the admin entered except its
`#` part. A script there can read the `#` part too. Kiln can't control what
that site does, including its own redirects. An embed doesn't move by itself,
so the visitor has to use its link or the address shown. Each client library
gives `redirect_url` to your app without following it.

Kiln keeps each form's address and the site's list as site configuration.
Neither one is taken from visitors' answers. See
[What visitors see](forms.md#what-visitors-see).

### Preview tokens (opt-in, short-lived)

A preview link carries a **signed token** that grants read access to the full
draft JSON (including unpublished blocks) for **1 hour**. The token is bearer
authorization — anyone with the link can view that draft until it expires. The
`/preview` endpoint is tightly rate-limited per IP.

### Transactional & workflow email

These kinds of email leave the system via the configured Swoosh adapter:

- **Auth email** — confirmation, password reset, magic-link sign-in, and a
  site invitation or "you were added to a site" notice (#2135). An invitation
  goes to an address an admin typed, which may belong to someone with no
  account. The invitation mail names the site, the tier and the inviting
  admin's display name ("An administrator" if they have none, never their
  email).
- **Second factor added** (#2247), to the account's own address, whenever an
  authenticator app is set up or replaced or a passkey is added. It names the
  kind of factor, the time, a browser and platform family ("Firefox on
  macOS", reduced from the user agent, which is not sent) and the site it was
  added from; never the secret, recovery codes, or the passkey's name or
  credential id. It goes through the instance relay (`KilnCMS.Mailer`), never
  a site's own, cannot be muted, and is not sent to an erased account
  ([We email you when a second factor is added](two-factor-auth.md#we-email-you-when-a-second-factor-is-added)).
- **Two-step sign-in setup code** (#2247), to the account's own address, when
  a session that signed in with only a password sets up a second factor its
  site requires, past the deadline. It holds a six-digit code (valid 10
  minutes), the site's name and a link to reset the password. It goes through
  the site's own relay when it has one, in English, at most three an hour per
  address. The code is never stored: the setup page keeps only a keyed hash in
  memory for the length of the visit
  ([When the emailed code is asked for](two-factor-auth.md#when-the-emailed-code-is-asked-for)).
- **Workflow email** — review-requested / published / changes-requested
  notifications to the relevant admins or author, comment and @mention
  mail, and task mail (a task assigned, the daily task digest). Nothing goes
  to an erased account (#2774). The job carries ids only, and the worker
  reads the recipient, their address, the actor's name, the title and the
  comment or task when it sends (#3019): mail queued before the account was
  erased is not sent, mail goes to the address the account holds at that
  moment, and nothing is sent for content trashed or deleted, a comment
  deleted, or a task completed, deleted or reassigned in the meantime.
  Under `KILN_WORKFLOW_MAIL_CONTENTS=minimal`, the default under
  `KILN_CRYPTO_PROFILE=pq_required`, it holds no title, name, comment or note,
  only a link to the reader's inbox or task list
  ([What workflow and task mail says](environment-variables.md#what-workflow-and-task-mail-says)).
  See
  [Who workflow and task mail goes to](#who-workflow-and-task-mail-goes-to)
  for the rule each event re-checks when it sends.
- **Registration email** (#2251), about a site's registration approval queue:
  - to each of the site's admins, "Registrations are waiting for approval on
    (site)", once an applicant has confirmed their address. It names the site
    and links to the queue and to the setting that mutes it; it carries no
    applicant's address or name. One per admin per unread notice, not one per
    applicant.
  - to the applicant, the decision: approved (with a sign-in link) or "wasn't
    approved", one neutral sentence with no reason and no free text. A
    rejection goes only to an address the applicant has confirmed, and
    nothing goes to an erased account.

  Both are sent for the site, so they go out through the site's own SMTP
  relay when it has one switched on (#1322).
- **Form notification** (#2992, #3826), to the one address an admin typed as
  the form's **Notify email**, which needs no account. It holds either the
  form's name and every submitted answer, or only the site's name and a link
  to the form's entries, as the form's **What the email contains** says. The
  default is the answers, or the link under
  `KILN_CRYPTO_PROFILE=pq_required`. Only an administrator of the site can
  open the link. It goes out through the site's own SMTP relay when it has
  one switched on
  ([Choose what the notification contains](forms.md#choose-what-the-notification-contains)).
- **Form confirmation** (the autoresponder, #468), to the address the visitor
  typed, when the form has it switched on. It holds the text an admin wrote,
  with the visitor's answer in place of each `[field:…]` token. Only choices,
  numbers, dates and that address have one: text a visitor typed is not
  repeated in the automatic reply
  ([Answers the autoresponder may repeat](forms.md#answers-the-autoresponder-may-repeat)).
- **Security alert email** (#2245), to a site's member admins about that
  site's alerts and silencing notices, and to every platform admin about the
  platform's alerts ([Security alerts](security-alerts.md)). It names the
  site and what happened, with the time and the client's network (or full
  address, if the site opted in); never another person's email address. It
  always goes through the **instance** relay (`KilnCMS.Mailer`), never a
  site's own: a site admin can change that relay, and alerts about the site
  must not depend on it.
- **Backup report email** (#2229), to current platform admins only, at the
  address their account holds when it is sent, through the **instance**
  relay (`KilnCMS.Mailer`), never a site's own: the backups are the
  instance's. Each admin chooses failures only (the default), every run, or
  off under **Backup emails** in `/editor/settings`; the bell notice of a
  failed or partly off-site backup is written whatever they choose. The
  jobs carry ids only (`run_id`, the `finished_at` of the outcome, and the
  recipient's `user_id`), and the worker reads the run, the account and its
  address when it sends, so no error text or address is written to a job
  row. It names the site, the backup's stamp, schedules or trigger, times,
  components, sizes and each destination's label, with up to ten error
  lines and the first line of each destination's error. Text taken from the run has credentials redacted and is
  display-sanitized, but an error line may still name a path or a host
  (from `pg_dump`, rclone or a destination), and that leaves the instance
  in the email. It never includes destination keys, file paths, checksums,
  or any person's name or address
  ([Reports and alerts](backups.md#reports-and-alerts-2229)).

The recipient address is, necessarily, the user's email. The **display name** in
the body is the user's chosen `name`, never the email local-part (#214); with no
name set it renders a neutral "An editor" / "A reviewer". Workflow and task
mail read that name when they send, so an actor erased after the mail was
queued is "An editor" too. Each user can mute
workflow email per-event in `/editor/settings` (**Email notifications**), and a site admin can mute the
registration email there (**New registrations**) and the email of site
security alerts (**Security alerts**); the in-app notice is still written.
A workflow email muted after it was queued, while it waits or retries, is not
sent: the worker checks the preference again when it sends (#3019). Task
mail (assignment and digest) has no preference and cannot be muted; the
**Email notifications** section says so (#3039).
Platform security alerts and silencing notices cannot be muted. A platform
admin's **Backup emails** choice, like the site security alert mute, can be
changed only by the account holder.

Configure the sender and adapter in `config/runtime.exs`
(`config :kiln_cms, KilnCMS.Mailer, …` and `:email_from`).

### Who workflow and task mail goes to

The recipients of a workflow or task mail are chosen when the event happens,
and the job can wait or retry for about 15 hours before it is sent. When it
runs, each job re-checks its own event's rule, through the same function
that chose the recipient, and sends nothing if the rule no longer holds
(#3037):

| Mail | Sent only if, when it is sent, the recipient is |
|------|------|
| Review requested | an admin of the site: a member admin, a platform admin, or someone with a live temporary admin grant |
| Published, returned to draft | the content's author |
| Comment added, comment resolved | someone with a comment on the comment's thread, or the content's author, and able to open threads on the comment's content type (an admin, or an editor whose read scope covers it) |
| Mentioned | on the site's mention roster (an active member; on the default site, an account with no site memberships at all; on any site, a platform admin with none), or on the comment's thread, or the content's author, and in every case able to open threads on the comment's content type |
| Task assigned | the task's assignee, with the task still open and on a content type they can open |
| Task digest | sent with only the lines whose task is still open, still theirs and on a content type they can open, each with the task's due date now; not sent if no line is left |

Then the address is checked against the instance suppression list and the
site's own (`KilnCMS.Mail.suppressed?/2`, #3036): an address on either is
sent nothing, and a list that cannot be read fails the job, which retries.
A mail stopped by any of these completes its job and logs one `info` line
with the job id and the reason, never the address.

Each event re-checks its own rule and no other. Being removed from a site
stops a review request, but not a comment notice to someone still on the
thread, a notice to the content's author, or task mail to the assignee
([#3048](https://github.com/The-Verscienta/kiln_cms/issues/3048)). Someone
removed from the only site they belonged to has no membership left, or a
rejected one that grants nothing when the default site requires approval. The
mention roster reads such an account the way every other permission does
(`KilnCMS.Accounts.Scoping.effective_tier/2`): one with no membership counts
on the default site only, so on any other site a queued mention to them is not sent, unless they
wrote the content or are on its thread
([#3047](https://github.com/The-Verscienta/kiln_cms/issues/3047)). A platform
admin with no membership is on every site's roster.

A job queued by a release before 1.11 carries the address, not an id. This
release no longer reads it (#3888): the job is cancelled unsent and listed as
a delivery failure
([Releasing](releasing.md#rolling-back-past-workflow-and-task-mail-jobs-that-carry-ids)).

### Optional subprocessors

| Subprocessor | Sends | Enabled by | Disable |
|--------------|-------|-----------|---------|
| **Meilisearch** | **Public** published content only — title, slug, locale, excerpt and the denormalized body (`search_text`), plus `org_id`/`type`/`published_at` facets. No SEO fields and no actor data — never audience-gated or passphrase-locked documents, which are actively removed from the index rather than skipped (#1006, #496). The index has no audience facet and its queries are anonymous, so anything in it is readable by anyone who can reach it. | `config :kiln_cms, KilnCMS.Search.Meilisearch, enabled: true` — or, for one site, that site's admin at `/editor/site-search` (#1558), which sends that site's content to an instance the site chose | `enabled: false` (default) — no content write talks to it. A site's own instance: switch it off or remove it on that page. |
| **S3 / MinIO** | Uploaded media blobs | `config :kiln_cms, KilnCMS.Storage, adapter: KilnCMS.Storage.S3` | Default is `KilnCMS.Storage.Local` (no third party). |
| **LLM provider** (SEO drafting) | On an editor's explicit request: the page title, excerpt, headings, existing SEO values and body text (truncated) | `config :kiln_cms, KilnCMS.Seo, generator: …, model: …` — or `SEO_MODEL` | `generator: nil` (default) — no module is called. Pointing `model:` at an on-prem endpoint (`ollama:`/`vllm:`) keeps content in the deployment; Kiln logs a warning at boot and shows an editor notice when the configured provider is third-party. See `docs/seo.md`. |
| **Stripe** (paid memberships) | The member's email address at checkout, and the tier's price id. Card details never touch Kiln — the member is redirected to a provider-hosted page. Kiln stores only the returned customer/subscription ids. | An admin storing API credentials in `/editor/billing` | **Off by default** — with no credentials `KilnCMS.Billing.configured?/0` is false, no tier is offered, the checkout and webhook routes 404, and no request is made. "Disconnect" in the console clears the keys. See [Paid memberships](memberships.md). |
| **kilncms.dev release feed** | **Nothing about this instance.** An unauthenticated GET of kilncms.dev's published `release` entries, sent only when an admin opens `/editor/system` (#1877), or a platform admin opens `/editor/security-posture`, or calls `GET /api/security/posture` with their credential (#2521), while no answer is cached (one background request, which the page does not wait for, #2252). The request carries a bare `KilnCMS` user-agent and a fixed query — no version, no identifier, no content — and kilncms.dev keeps no client IP for that route. Not asked by a fork or mirror (`KILN_UPDATE_REPO` / `KILN_UPDATE_RELEASES_URL` set) unless `KILN_UPDATE_FEED_URL` says so. | **On by default**, with the GitHub check | `KILN_UPDATE_CHECK=false` (both), or `KILN_UPDATE_FEED_URL=false` (this one only) |
| **GitHub (api.github.com)** | **Nothing about this instance.** An unauthenticated GET for the upstream repo's latest release, sent only when an admin opens `/editor/system` (or `/editor/security-posture`, or a platform admin calls `GET /api/security/posture`, with nothing cached) and the kilncms.dev feed above failed or is off. The request carries a bare `KilnCMS` user-agent — no version, no identifier, no content — so GitHub sees only the originating IP. | **On by default** (it needs no credential, so there is no unset secret to imply consent) | `KILN_UPDATE_CHECK=false` |
| **hex.pm** (plugin health check) | **The package name and version of each plugin locked from hex.pm**, in the URL path: two unauthenticated GETs per plugin (`/api/packages/<name>` and `/api/packages/<name>/releases/<version>`), with a bare `KilnCMS` user-agent and nothing else. hex.pm sees them together with the server's IP, so it can tell which plugins this installation runs. Sent only when a platform admin opens `/editor/system`, opens `/editor/security-posture` or calls `GET /api/security/posture` while no answer is cached (one background check), or selects **Check plugins now**, or calls `POST /api/security/plugin-health/check` with their credential (#3136): those two force a round, at most one forced round a minute per node between them; one round per node at a time, which a second page, press or call joins instead of asking again (#2565); cached 24 h per node, 15 min after a failure or a round cut off at its 75 s limit, in which case the packages not reached are not asked (#2244). Never sent for a call to `GET /api/security/plugin-health` (#2571), which reads only that cache; the posture call and the `POST` above still send it. Not sent for git, path, private-repo or `projects/` plugins. | **On by default**, whenever some plugin comes from hex.pm | `KILN_PLUGIN_HEALTH_CHECK=false`, or `KILN_UPDATE_CHECK=false` with `KILN_PLUGIN_HEALTH_CHECK` unset |
| **kilncms.dev security notices feed** (plugin health check and core security notices) | **Nothing about this instance.** An unauthenticated GET of the published `security_notice` entries (up to five pages, same origin only), with a bare `KilnCMS` user-agent and a fixed query. One fetch, cached 24 h per node (15 min after a failure), serves two readers. The plugin health check asks it at the same moments as the hex.pm row (`POST /api/security/plugin-health/check` included), when some plugin comes from Hex, git or a path; a forced plugin round forces this fetch too, under the feed's own floor of one forced request a minute per node. The core's notices check (#2522) asks it, with no plugin installed too, when a platform admin opens `/editor/system` or opens `/editor/security-posture` or calls `GET /api/security/posture` (one background request) with nothing cached, or selects **Check now** on System (at most one forced request a minute). `GET /api/security/plugin-health` (#2571) never asks it, for either reader. Not asked by a fork or mirror, or with `KILN_UPDATE_FEED_URL=false`, unless `KILN_SECURITY_NOTICES_URL` names a feed. | **On by default** | `KILN_SECURITY_NOTICES_URL=false` (both readers). Otherwise each reader has its own switch: `KILN_UPDATE_CHECK=false` stops the core's reader, and the hex.pm row's switches stop the plugin reader. `KILN_PLUGIN_HEALTH_CHECK=false` alone does not stop this request. |
| **The node's DNS resolver** (crawler verification) | **A visitor's IP address**, as a reverse (PTR) query for its `in-addr.arpa` / `ip6.arpa` name, then a forward (A or AAAA) query for up to two of the names it returns that fall under a search engine's domain. Sent only for a public delivery request (a page, `/search`, a media download or stream) whose `User-Agent` names Googlebot, Google-InspectionTool, Storebot-Google, bingbot, Applebot, YandexBot, Baiduspider, SeznamBot or MojeekBot, from a public address that is not a trusted proxy, is not in the claimed engine's fresh published IP list (next row), and was not checked recently: at most three queries per address, then cached on that node for 6 h (verified), 1 h (proven false) or 5 min (no answer) (#2254, [ADR 0058](decisions/0058-crawler-verification-sends-a-visitors-address-to-the-dns-resolver-by-default.md)). The queries go to the nameservers in the node's `/etc/resolv.conf` (your host's, your cloud's, or a public resolver you chose), which resolve them through the internet, so the operator of the address's reverse zone (usually its ISP or hosting provider) can also see the query. No user agent, path or other request data is sent. With the smart 404 guard on (`KILN_SCANNER_BLOCKING`), a node whose lookups have had no answer for a minute also sends at most one PTR query a minute for a fixed address, `8.8.8.8` by default, to check that its resolver works; it carries no visitor data (#2588). A DuckDuckBot claim is never sent to DNS: it is checked against DuckDuckGo's published list only (#2586). | **On by default** | `KILN_CRAWLER_VERIFICATION=false` |
| **Google, Microsoft (Bing), Apple and DuckDuckGo** (published crawler IP lists, crawler verification) | **Nothing about this instance or its visitors.** Unauthenticated HTTPS GETs of four fixed URLs (`developers.google.com/static/crawling/ipranges/common-crawlers.json`, `www.bing.com/toolbox/bingbot.json`, `search.developer.apple.com/applebot.json`, `duckduckgo.com/duckduckbot.json`) with a bare `KilnCMS` user-agent and no query, cookie, version or identifier, so each vendor sees only the fetching node's IP address. Sent by one node every 6 hours (`KILN_CRAWLER_RANGES_CRON`), plus a fetch of a missing or stale list that a node queues about 20 seconds after it starts and at its 10-minute checks, at most one job per 10 minutes across the cluster (#2586). The lists are kept in memory only and passed to the other nodes over the cluster's own connection. Visitors' addresses are compared against the lists locally and never sent. | **On by default** (scheduled, unlike the rows above) | `KILN_CRAWLER_RANGES=false`, or `KILN_CRAWLER_VERIFICATION=false`. `KILN_CRAWLER_RANGES_CRON=false` stops the automatic fetches only |
| **Have I Been Pwned (api.pwnedpasswords.com)** (breached-password check) | **The first five hex characters of the SHA-1 of a new password**, as the path of `GET /range/<prefix>` (the k-anonymity range API), with `Add-Padding: true` and a bare `KilnCMS` user-agent, and nothing else: no account, address, site or full hash. The provider sees that prefix together with the server's IP. Sent each time someone sets a password (registration, change, reset by token, first-run setup, accepting an invitation with a password) on a site whose policy is not **Off**, or whose setter administers a site whose policy is not (#2408). Also at each password sign-in of an administrator of a site that ticked **Also check administrators' passwords when they sign in** (off by default, #2407); the same prefix is sent at every such sign-in. Nothing is cached; a failure accepts the password or lets the sign-in through (#2240, [ADR 0031](decisions/0031-the-breached-password-check-calls-a-third-party-by-default-and-fails-open.md), [ADR 0085](decisions/0085-an-administrators-password-answers-to-the-strictest-policy-of-every-site-they-administer-and-is-checked-at-sign-in-only-where-a-site-asks.md)). | **On by default** (policy **Warn**); at sign-in, off by default | `BREACHED_PASSWORD_CHECK=false` (the whole deployment). A site admin's policy **Off** stops it for that site while the policy can be read, except for someone who also administers a site that checks (if it can't be read, the site is treated as **Warn**, so only the variable is a guarantee). `BREACHED_PASSWORD_POLICY=off` alone does not: a site's saved choice wins over it. `KILN_UPDATE_CHECK=false` does not stop it. |
| **Cloudflare (Turnstile), Google (reCAPTCHA) or a plugin's provider** (human verification) | **From the visitor's browser:** the provider's script and frame, which see the visitor's IP address and browser details, loaded only while a check is on screen (a sign-in or registration past its threshold, registration set to always, or a form that asks for a check, once it scrolls into view). **From the server:** a `POST` to the provider's verification URL with the secret key and the visitor's token for each check, plus the visitor's IP address only with `send_remote_ip: true`. On a site with its own keys (#2505), its forms load the provider the site chose and send their tokens to the site's own account there; `send_remote_ip` stays the operator's setting. A site admin testing the saved keys sends the secret key and the fixed token `kiln-outage-probe`. A sign-in or registration that needs a check and arrives with no token can also send the outage probe: the secret key and the fixed token `kiln-outage-probe`, never an address or anything else about the attempt, at most once per node every 30 seconds (#2499). Tokens are never logged ([Human verification → Privacy](human-verification.md#privacy)). | Off by default: `CHALLENGE_PROVIDER`, `CHALLENGE_SITE_KEY` and a secret all set; for one site's forms, also that site's admin saving its own keys at `/editor/human-verification` | `KILN_CHALLENGE_DISABLED=1` stops all of it, and `CHALLENGE_FORMS=false` stops it on forms, sites' own keys included. Leaving `CHALLENGE_PROVIDER` unset stops only the operator's. `outage_probe: false` stops only the probe. |

If you enable any of these, add it to your DPA's subprocessor list. Note the
update check (kilncms.dev release feed and GitHub), the security notices
feed, the plugin health check (hex.pm), crawler verification (the DNS
resolver and the four vendors' published lists) and the breached-password
check (Have I Been Pwned) are
the entries that are **on by default**, and the published lists are the one
fetched on a schedule rather than in answer to something a person did. hex.pm learns something about the
installation (which plugins it runs; [ADR 0032](decisions/0032-a-default-on-check-that-tells-a-third-party-about-the-installation-follows-the-update-check-switch.md)
records when that is allowed by default), crawler verification is the one that
sends a visitor's IP address out: if your resolver is a third party's (a
public resolver, or your cloud's), list it. The breached-password check sends
a five-character fragment of a new password's hash, never the password
([ADR 0031](decisions/0031-the-breached-password-check-calls-a-third-party-by-default-and-fails-open.md)).
If your deployment must make no
third-party requests at all, set these explicitly rather
than relying on leaving something unset:

- `KILN_UPDATE_CHECK=false` turns off the update check, the
  core's security notices check and the plugin health check (unless
  `KILN_PLUGIN_HEALTH_CHECK` is set).
- `KILN_CRAWLER_VERIFICATION=false`
  stops the DNS lookups and the published-list fetches
  (`KILN_CRAWLER_RANGES=false` stops only the fetches).
- `BREACHED_PASSWORD_CHECK=false` stops the breached-password check. No other
  variable does: `KILN_UPDATE_CHECK` does not cover it, and a site's own
  policy overrides `BREACHED_PASSWORD_POLICY`.

## Retention & automated purge

The retention jobs in this table are AshOban triggers wired through the Oban `Cron`
plugin; they run as trusted system jobs (no actor). The form submission
retention job is the exception: a plain Oban cron worker that runs as its own
system actor, `:form_retention`, which may only read forms and the site
default and run `:prune_expired` ([policy matrix](policy-matrix.md)).

| Data | Default retention | Trigger (cron) | Config key |
|------|-------------------|----------------|------------|
| Expired auth tokens | purged within ~24h of expiry | `Token` `:expunge_expired` (`0 4 * * *`) | — (driven by token expiry) |
| Recorded search queries | 90 days since last search | `SearchQuery` `:purge_expired` (`0 3 * * *`) | `config :kiln_cms, :search_analytics, retention_days: 90` |
| Daily view buckets | 400 days since first recorded | `ContentViewDay` `:purge_expired` (`15 3 * * *`) | `config :kiln_cms, :view_analytics, retention_days: 400` |
| Daily referrer buckets | 400 days since first recorded | `ReferrerDay` `:purge_expired` (`30 3 * * *`) | `config :kiln_cms, :view_analytics, retention_days: 400` (shared with view buckets) |
| Recorded 404 paths | 30 days since last hit | `MissedPath` `:purge_expired` (`40 3 * * *`) | `config :kiln_cms, :missed_paths, retention_days: 30` |
| Trashed (soft-deleted) content | 30 days since it was last trashed; restoring it and trashing it again starts over, even while the purge is running | every content type's `:purge_trashed` (`0 3 * * *`), running `:purge_expired` | `config :kiln_cms, :trash, retention_days: 30` (compile-time) |
| Site invitations | 30 days past expiry (expiry is 7 days after the last send) | `Invitation` `:prune_expired` (`35 4 * * *`) | — (fixed, `KilnCMS.Accounts.Invitations.prune_after_days/0`) |
| Spam form submissions | 30 days since the submission arrived; an entry whose status only a newer release knows is not treated as spam (#3508) | `FormSubmission` `:prune_spam` (`35 3 * * *`) | `config :kiln_cms, :forms, spam_retention_days: 30` (compile-time) |
| Form submissions, every status (#2265) | kept forever unless set: the form's own `retention_days`, else the site default (`FormRetentionSettings`), counted from when the submission arrived | `KilnCMS.Forms.RetentionWorker`, an Oban worker running `FormSubmission` `:prune_expired` for each form of each site (`40 3 * * *`), 1,000 rows per transaction (#3813) | per form on its **General** tab and per site on **Forms → Form settings**; the schedule is `KILN_FORM_RETENTION_CRON` (`false` turns it off) |
| Files attached to form submissions (#2263) | as long as the submission. Then the file goes within a minute or so, by a job the deletion queues, or at the next hourly run. A file stored for a submission that was then refused (the form filled up meanwhile, say): about a minute. An upload cut short before that: 60 minutes. A file refused by a check or the scanner is never stored. A file whose store is away or isn't the one Kiln put it in is kept until that store is back, its name already cleared | `KilnCMS.Forms.FileSweepWorker`, an Oban worker (`20 * * * *`, and after each deletion) | the schedule is `KILN_FORM_FILE_SWEEP_CRON` (`false` turns it off; deletions still queue their job) |
| Webhook delivery log | 30 days since the delivery was written; a failed retraction is kept, and so is a row whose status only a newer release knows, until a release that knows it runs again (#3508) | `WebhookDelivery` `:prune_deliveries` (`20 3 * * *`) | `config :kiln_cms, :webhooks, delivery_retention_days: 30` (compile-time) |
| Read-back checks | 90 days since the change; kept longer: the newest check that saw each document at its address, and what later contradicts it | `ReadbackCheck` `:prune_readback_checks` (`40 3 * * *`) | `config :kiln_cms, :readback, retention_days: 90` (compile-time) |
| Payload of a kept failed retraction | cut to the document's identity 30 days after the delivery was written | `WebhookDelivery` `:scrub_retraction_payloads` (`25 3 * * *`) | the same `delivery_retention_days` |
| Fediverse delivery log | 30 days since the delivery was written | `Federation.Delivery` `:prune_deliveries` (`40 3 * * *`) | — (fixed) |
| Rate-limit and sign-in counters | the counter's window (one minute to six hours); a failed-sign-in tally one hour longer | `ThrottleCounter` `:prune` (`*/5 * * * *`) | — (fixed by each budget's window) |
| Crawler first sightings | 48 hours since the client's last 404 miss | `CrawlerSighting` `:prune` (`41 * * * *`) | `config :kiln_cms, KilnCMS.CrawlerVerification, listing_ttl_ms:` (code config, no environment variable) |

The fediverse delivery log's job deleted nothing in 1.18.1 and earlier (#4057),
so its first run after an upgrade starts on every row older than 30 days. A
large backlog can take more than one night.

A compile-time key is baked into the trigger's filter, so changing it needs a
rebuild; there is no environment variable for it. Some personal data is on no
schedule at all and is kept until someone removes it: form submissions that
aren't spam (unless an admin set a retention for the form or the site),
newsletter subscribers, both mail suppression lists, fediverse
followers (dropped only after failed deliveries) and in-app notifications.
See [What personal data we store](#what-personal-data-we-store) for how each
is removed.

View buckets keep a longer window than search queries on purpose: a bucket is
`(content type, id, UTC day, count)` with no query text and no visitor data, so
the limit is a capacity choice rather than a privacy one, and 400 days is the
smallest window in which year-over-year comparisons always resolve. The all-time
`content_views` counter is never purged, so totals stay correct as buckets age
out — which is also why the two will not sum to the same number.

### Job args retention

Background work is queued as Oban jobs, and a job's args are kept in two
places: the `oban_jobs` row, which Oban's Pruner deletes 7 days after the job
finishes (`config/config.exs`); and the `extra` of a Sentry event the job
raises. They are not in the log: Kiln writes each job's `job:start`,
`job:stop` and `job:exception` lines through `KilnCMS.Jobs.Logger`, which
logs the worker, queue and attempt but never `args`, `meta` or `tags`, and
replaces email addresses in an exception's message with `<redacted>`
(#3668, [Job log lines](observability.md#job-log-lines)). Releases before
#3668 used Oban's own logger, which printed every job's args at `info` on
each run, so log lines they wrote can hold any of the keys below. Most jobs
carry only ids. These do not. The rule behind the list, and the alternatives it rejected, is
[ADR 0077](decisions/0077-a-job-carries-ids-or-sealed-data-and-its-private-arg-keys-are-dropped-when-it-finishes.md).

- **Mail** (#1843). A mail job carries the message's addresses in the clear,
  for the delivery panel, and its subject and bodies **sealed** (encrypted
  with a key derived from `SECRET_KEY_BASE`), because a magic link, a
  password reset, a sign-in unlock link (#2250) or a site invitation (#2135)
  is a credential. The sealed message is dropped from the row when the job
  finishes, and from a Sentry event's `extra.args`, together with the
  recipient (`to`) and the subject (#3668). The recipient's address
  stays in the row until the Pruner deletes it, or until the person is
  erased, which strips it from finished mail jobs (#3019). Account mail also
  carries the id of the account it is for (`user_id`), and is sent only
  while that account still exists, is not erased, and holds the address the
  job is addressed to (#3035). Otherwise the job drops the address and the
  message and completes without sending. Erasure drops them from the
  account's jobs still waiting to run; see
  [Account mail still waiting to run](#account-mail-still-waiting-to-run).
  A job queued by a release before 1.11 has no `user_id` key and is never
  sent (#3045): it is cancelled when it runs, listed as "not sent" on
  `/editor/mail` (and the site's `/editor/site-mail`), and its address and
  message are dropped from the row, which gains `"unsent": true`.
- **Workflow and task mail** (#3019). Review requests, published and
  returned-to-draft mail, comment and mention mail, task assignments and
  task digests carry ids: the recipient (`user_id`), the site, the content,
  the acting account (`actor_id`), the comment or task, and for a digest the
  task ids, content ids and due dates it lists. The worker reads the address, the
  names, the title and the comment excerpt or task note when it runs, so
  none of them is in the row or a Sentry event. A job queued by a release
  before 1.11 carries the address, title, actor name and excerpt or note
  itself. This release no longer reads them (#3888): the job is cancelled
  unsent, listed as a delivery failure on `/editor/mail` and the site's
  `/editor/site-mail`, and those keys are dropped from the row. What stays is
  ids and `"unsent": true`, which records that the mail was not sent.
- **Form notifications and autoresponders** (#2992). Jobs queued by this
  release carry the form's, site's and submission's ids only, and the worker
  reads the submission when it runs. A job queued by a release before 1.11
  carries the submitted `data`, and the autoresponder's `to` address. This
  release no longer reads them (#3445): the job is cancelled unsent, listed as
  a delivery failure on `/editor/mail` and `/editor/site-mail`, and both are
  dropped from the row.
- **Automation** (#2992). `DispatchWorker` and `RuleWorker` jobs carry the
  event's payload: the serialized document as it was when the event fired,
  drafts included (an `in_review` or `returned_to_draft` event carries the
  draft). A reaction needs that snapshot, so it cannot be read back by id.
  Since 1.12 it travels **sealed** (`"sealed"`, encrypted with a key derived
  from `SECRET_KEY_BASE`), so a pending job's row holds ciphertext. The rule job
  keeps the event, the rule id and the document id in the clear: they are
  what its uniqueness check compares. The sealed payload is dropped from the
  row when the job finishes. A job queued by a release before 1.12 carries
  the payload in the clear (`"payload"`). This release no longer reads it
  (#3445): the job is cancelled without running its rule, and the payload is
  dropped from the row. See [#2992](https://github.com/The-Verscienta/kiln_cms/issues/2992).

For a Sentry event raised by any of these form, automation, workflow mail or
task mail jobs, the keys above are dropped from `extra.args`, and so are the
variables of every stack frame, which can quote the same data (or, for a
workflow or task mail job, the recipient's account it read).

"Finishes" means completed, canceled, discarded or failed for the last time.
A form or automation mail job skipped because its recipient is on a
suppression list (#3051) completes, so it drops these keys too; one that
retries because a list could not be read keeps them until its last attempt.
A job that fails with attempts left keeps its args, because it runs again. A
job killed mid-run (past the shutdown grace period, or by its timeout) runs
none of its own code when `Oban.Lifeline` later discards it, so it keeps its
args; `KilnCMS.Jobs.PrivateArgsScrub` drops the form, automation, workflow
mail and task mail keys from such rows, and from rows finished under an
earlier release. It runs ten
minutes after each boot and daily at 04:50 UTC (`KILN_PRIVATE_ARGS_SCRUB_CRON`;
see [environment-variables.md](environment-variables.md)).
To run it by hand, for instance after restoring a backup taken before the
upgrade:

```bash
bin/kiln_cms eval 'KilnCMS.Release.scrub_job_args()'
```

`KilnCMS.Release.scrub_mail_jobs()` does the same for mail jobs' messages.

What is not covered:

- A **backup** taken while a job held its args holds them too, until it is
  deleted.
- A **`form.submitted` webhook** keeps the whole submission in its delivery
  ledger row (`webhook_deliveries`) until that is pruned (30 days by
  default), and there is no way to delete one row before then
  ([#2994](https://github.com/The-Verscienta/kiln_cms/issues/2994)). The
  webhook's job itself carries only the delivery's id.
- An **account mail job already running** when the erasure commits can
  still deliver its message. Erasure removes the address and the message
  from its row, and if that attempt fails, the retry is withheld.

### Account mail still waiting to run

Account mail is mail about an account, to that account's address: a
password reset, a magic link to an account, a confirmation, a sign-in unlock
link, a "you were added to a site" notice, registration notices and
decisions, second-factor notices, sign-in alerts, security alerts and API
key reuse alerts (#3035). Each job names the account it is for (`"user_id"`
in its args). Mail to an address with no account behind it is not account
mail: a site invitation, a newsletter confirmation, a magic link requested
for a bare address. Its job has a `"user_id"` of `null`.

**When it runs**, `KilnCMS.Mail.DeliveryWorker` reads the account. It sends
the mail only while the account exists, is not erased, and still holds the
address the job is addressed to (compared case-insensitively). Otherwise it
removes the address and the message from the row, logs one `info` line with
the job id and the reason (`erased`, `no_account`, `no_address` or
`address_mismatch`, never the address), and completes the job. Nothing went
wrong, so it is not listed as a delivery failure on `/editor/mail`. The same
check stops mail queued to an address the account has changed since. An
account that cannot be read fails the attempt, which retries on the mail
backoff; if the last attempt fails too, the address and the message are
removed from the row and the job is discarded.

**When the account is erased**, every account mail job for it not yet
finished (`available`, `scheduled`, `retryable`, `executing` or
`suspended`) is withheld in the erasure's transaction
(`KilnCMS.Mail.withhold_pending/1`): it loses its address and its message
and gains `"withheld": "erased"`. When it runs it completes without sending
anything. A request that read the old address before the erasure committed
can still queue a job after it; that job names the account, so the check
when it runs stops it.

**A job queued by a release before 1.11** has no `"user_id"` key, so nothing
in the row says who it was for, and erasure does not withhold it. It is never
sent (#3045): when it runs it is cancelled, and its address and message are
dropped. Until then the row keeps both, the message sealed, also after the
person is erased:

- while the job waits, which lasts as long as the `mail` queue is paused if
  it is;
- if the node running its last attempt was lost and `Oban.Lifeline` discarded
  the job, until the Pruner deletes the row, 7 days later;
- if the database update that drops them fails when the job is cancelled
  (it is logged, not retried), also until the Pruner deletes the row.

A node on 1.19.1 or earlier still sends such a job. To check that none is
left before you upgrade or roll back, see
[Account mail that names its account](releasing.md#account-mail-that-names-its-account).

### Security log retention (#2241)

The security log (`security_events`) is pruned daily by
`KilnCMS.Security.PruneWorker` (`20 3 * * *`; `KILN_SECURITY_LOG_PRUNE_CRON`,
`false` disables). The window is per site: 365 days by default, set by an admin on
`/editor/security-log`, and `0` keeps events forever. Any other window is at
least the operator's minimum, `KILN_SECURITY_LOG_MIN_RETENTION_DAYS` (90 days
when unset, `1` to `36500`). Only the operator can lower it: a site that wants
a shorter window for data minimisation needs the operator to lower the
minimum. A site whose saved window is below the minimum keeps events for the
minimum, and the prune never deletes an event younger than it. Erasure is
unaffected: it scrubs a person's events whatever their age. It holds raw IP addresses
and user agents, so with `0` (or the cron off) they are kept until the person is
erased. It is not one of the AshOban triggers in the table above. The staging
scrub deletes the whole table from a clone. See [Security log](security-events.md).

The instance security log (`instance_security_events`, #2541: events about the
installation rather than a site, such as a canceled backup) is pruned by the
same job, first, on `KILN_INSTANCE_SECURITY_LOG_RETENTION_DAYS` (365 by default,
`0` keeps forever) rather than a site's setting, and the site minimum does not
apply to it. The staging scrub deletes it
too. See [The instance log](security-events.md#the-instance-log).

The security alert queue (`security_alert_dispatches`, #2245) is pruned every
hour (`17 * * * *`, `AlertDispatch` `:prune`): a row is deleted a day after its
alert window ends. No setting. The staging scrub deletes the whole table.

### Auth token retention (#218)

`User` sets `store_all_tokens? true`: every issued token (sign-in, reset, magic
link, confirmation, and the revocation markers) is persisted in `tokens` so it can
be individually verified and revoked. Each row holds the jti, subject
(`user?id=<uuid>`), purpose, expiry, and any `extra_data`.

A sign-in session's row also carries what the *Active sessions* list in
settings shows (#1823): a browser family and an operating system name
(`"Firefox"`, `"macOS"` — reduced from the user agent, which is not stored),
when the session was last used (written at most every five minutes), and the
jti of the remember-me cookie issued to the same browser, so signing that
session out retires the cookie too. No IP address is recorded. These fields
live and die with the row: the nightly sweep below removes them with it.

Since #2246 a session's row and its remember-me row also record the site
(`org_id`) they signed in on, and a revoked row records why (`revoked_reason`:
`idle` for the site's idle timeout, `admin_sign_out_all` for an admin's "sign
out everyone", empty otherwise), so the sign-in page can tell the person.
`last_used_at` is now also written on the remember-me row, and by signed-in
page requests and console clicks as well as page loads: at most every five
minutes, or every tenth of the site's idle timeout when it has one (never more
often than every 30 seconds). The site's own settings row
(`site_session_policy`) holds two timeouts, when they last changed and when an
admin last signed everyone out; it names no person.

One row in that table is **not** an issued token: `purpose: "pending_sign_in"`
(#743), written once per completed *headless* two-factor sign-in to make the
pending blob single-use. It carries no credential — the jti is a random nonce,
not a JWT — but it is still a timestamped record that a given account completed
a second factor, so it counts as personal data for a DSAR or an erasure review.
It is written independently of `store_all_tokens?`, expires 301 seconds after
the sign-in, and is removed by the same nightly sweep below.

A sign-in unlock link (#2250) is a stored token with `purpose:
"sign_in_unlock"`, written when the link is mailed. Its `extra_data` holds
`act` (`"sign_in_unlock"`), `org` (the id of the site it was asked for on) and
`ed`, an HMAC-SHA256 of the account's email address keyed from the endpoint's
`secret_key_base`. Keyed, so the stored value cannot be matched against a list
of addresses without the server secret. Keyed from the current secret only,
too: after a `SECRET_KEY_BASE` rotation a pending link no longer matches and
is refused, though the rotation also lifts the pause it was for
([secrets-rotation.md](secrets-rotation.md#what-breaks)). It expires 15 minutes after it is
minted, is revoked when redeemed or when the password is changed or reset, and is
removed by the same nightly sweep. The mailed link itself also sits in the
mail job's args, sealed, until the job finishes (see *Job args retention*).

Without cleanup these rows would accumulate forever, so the nightly
`:expunge_expired` trigger (`lib/kiln_cms/accounts/token.ex`) deletes every token
whose `expires_at` has passed. **Operator-visible policy: an expired token is
removed within 24 hours of expiry.** Tighten by lowering the per-strategy token
lifetime (AshAuthentication `token_lifetime`) or raising the cron frequency.

A user erasure (below) additionally **revokes** all of that user's stored tokens
immediately, independent of the nightly job.

### Search query retention (#213) + disclosure (#220)

`search_queries` records the **normalized query text**, locale, a count, and the
last-searched timestamp — recorded only from the editor command palette
(`/editor/search`), and deliberately with **no actor, user id, or IP**. Because
the text itself can contain names, emails, or confidential titles, it is not kept
indefinitely: the `:purge_expired` trigger deletes rows last searched more than
`retention_days` (default 90) ago.

The search palette discloses this to editors inline ("Searches are logged
anonymously … purged after N days"), so the logging is not silent.

### 404 capture (#472)

`missed_paths` records the paths **public delivery couldn't serve**, so
`/editor/redirects` can show an admin what actually broke after a migration and
offer a one-click redirect for it. It is a counter table, not a request log: one
row per `(path, locale)` with a hit count, upserted atomically — a crawler
hammering one dead URL adds one row, not ten thousand.

Stored: the path, its locale, a count, and when it was last seen. **Not** stored:
IP, user agent, referrer, or actor. The path alone can still be incidentally
identifying, so rows are purged `retention_days` (default 30) after their last
hit.

Because anonymous traffic writes this table, three bounds apply, all in
`KilnCMSWeb.MissedPathTracking`:

* **junk filtering** — probe-shaped requests (`/wp-login.php`, `/.env`,
  `/.git/…`, asset extensions, absurd lengths) are dropped before any DB work.
  `.html`/`.htm` are deliberately kept: those are the legacy paths a migration
  off a static site leaves behind;
* **a per-site cap** (`max_paths`, default 5000) — at the cap a new path evicts
  the least-requested row rather than being refused. Refusing would let one
  cheap flood pin the table full of one-hit junk and deny the feature outright;
  with eviction, displacing a genuine row costs an attacker more traffic than
  that row has;
* **off-request writes** — the upsert runs in a supervised task, so delivery
  never waits on it and a spike drops counters rather than queueing 404s.

A path that carries a credential is never recorded (#2449). A mangled sign-in
or preview link (`/magic_link/<token>/x`, `/fr/password-reset/<token>/x`)
falls through to the 404 catch-all like any other dead URL, but the list is
visible to admins and a stored token is a working one, so the miss is dropped
before any DB work. The test is `KilnCMSWeb.RequestRedaction`'s: the path,
with its locale already stripped, starts with a route whose parameter name
contains `token` or `secret` (`/magic_link/:token`, `/auth/invite/:invite_token`,
`/preview/:token`, `/newsletter/confirm/:token` and the rest). A token route
name further in is an ordinary miss: `/products/magic_link/old-page` is
recorded. If the router cannot be read to build those patterns, every path
counts as a credential and nothing is recorded until it can (retried after 30
seconds).

The path recorded is the one delivery actually resolved against — routed and
percent-decoded, empty segments collapsed — so the tab's one-click redirect
writes a rule that fires, and one URL can't occupy several rows.

Turn the whole thing off with `config :kiln_cms, :missed_paths, enabled: false`;
delivery then does no extra work at all. `enabled` and `max_paths` are read at
runtime; `retention_days` is compile-time (it is baked into the purge filter),
so changing it needs a rebuild. The staging scrub purges the table.

## Subject-rights workflows

### Access / portability (GDPR Art. 15/20)

Any signed-in user can self-export their own data from **`/editor/settings` →
"Export my data"** — and a member from **`/account` → "Export my data"** — which
downloads `kiln-account-export.json` (profile, notification preferences, paid
memberships, the newsletter subscriptions linked to the account, with their
status, dates and segment names, and its site memberships;
no secrets, and none of the subscriptions' confirm or unsubscribe tokens).
With one site, or with `KILN_CONSOLE_HOST` set,
the export is deliberately **cross-organization**: it
answers "what do you hold about me" for the whole instance, not just the site the
request arrived on. Programmatically this is
`KilnCMS.Accounts.export_user_data/2`, served by
`KilnCMSWeb.AccountController.export/2` (scoped to `current_user`).

**With more than one site, set `KILN_CONSOLE_HOST` to offer that whole file.** Without
it the download is served on each site's own address, where code the site's admin
injected could read it. The file then holds the account and that site's rows only. Of
the account it holds the `id`, `email` and `name`, and leaves out `role`, `audiences`,
`confirmed_at`, `anonymized_at` and all of `notification_preferences`, which are one
value for every site and could tell of another. Its `covers` field says so:
`{"every_site": false, "org_id": "…", "note": "…"}`, or `{"every_site": true}` for the
whole file. A person can download the file on each site that lets them in. A site's
[admin allowlist](admin-allowlist.md) can refuse them the download. To answer a request
for everything at once, make the whole file on the server:

```bash
/app/bin/kiln_cms rpc 'KilnCMS.Accounts.get_user_by_email!("person@example.com", authorize?: false) |> KilnCMS.Accounts.export_user_data() |> Jason.encode!(pretty: true) |> IO.puts()'
```

`site_memberships` (#3010) lists the account's membership on each site, in
any status (`active`, `pending` or `rejected`): a registration waiting for
approval, or a rejected one that was kept, is data about the person too. Each
entry has `org_id`, `site` (the site's name), `status`, `role`,
`custom_role`, `granted_role`, `granted_role_expires_at`, `audiences`, `editable_types`,
`readable_types`, `field_grants`, `field_read_grants`, `inserted_at`,
`decided_at` and `expired_at`, oldest first. `expired_at` is when the site's
[registration expiry](account-administration.md#turn-away-unconfirmed-registrations-automatically)
turned the registration away (#2515), and `null` on every other row,
including once the registration is re-queued or approved. `custom_role`
(#3033) is the name of the membership's custom role, and `null` when it has
none; the role's description and grants are not in the export. A person can't
read roles, so Kiln reads the names for them, only for the roles on the
person's own memberships ([policy matrix](policy-matrix.md)). The memberships are read as the account itself, since its own rows are
the only ones it may read; if that read fails, the section is `[]` and the
failure is logged as an error. If the site names can't be read, the rows
still go out with `site` set to `null`, and likewise `custom_role` if the role
names can't be read; either failure is logged as an error.

### Erasure (GDPR Art. 17) — anonymization

Erasure is implemented as **anonymization**, not row deletion, so it reconciles
with audit-retention obligations (below). It is the `:anonymize` action, and it
runs in two ways:

- **A platform admin** runs `KilnCMS.Accounts.anonymize_user(user, actor: admin)`
  ([Removing an account](account-administration.md#removing-an-account)).
- **Rejecting a registration** (#2514), on a site whose **When you reject
  someone** setting is **Erase the account if the email address was never
  confirmed**, erases an applicant who never confirmed their address and whose
  account is nothing but that application. A standing site or platform admin
  rejects; the erasure runs in the same transaction as the `:registrations`
  system actor, which may erase that one account and no other
  ([Erase unconfirmed applicants you reject](account-administration.md#erase-unconfirmed-applicants-you-reject)).

Either way, it:

1. Replaces the email with a unique non-routable tombstone
   (`anonymized-<id>@deleted.invalid`) and clears the display name.
2. Scrambles the password hash so the credentials can never sign in again.
3. Resets the role to the least-privileged `:viewer` and restores default
   notification preferences.
4. Stamps `anonymized_at`.
5. **Revokes** every stored auth token for the subject (logs out everywhere,
   removes token PII) and every API key it owns, deletes its passkeys and
   external sign-in links, and clears its authenticator app and recovery
   codes. An erased account's API key is refused at sign-in whether or not it
   was revoked, with the same answer as any revoked key. (An account erased by
   a release that did not revoke its keys can still hold unrevoked ones;
   **API keys** on `/editor/api-keys` shows each as "Expired" until the
   erasure backfill below revokes it.) If the tokens cannot be revoked, the
   erasure fails and changes nothing, so it can be run again.
6. **Nulls `actor_id`** on the user's `document_events` and
   `billing_membership_events`, so both audit trails keep the *what* without the
   *who*.
7. **Clears `audiences`**, so a tombstoned account keeps no read access. (Before
   #337 Phase 2 this was missed: credentials were destroyed while access
   survived.) Since #2514 it is cleared in its own statement: before, the
   cleared value was dropped when the caller's copy of the account already
   read `[]` while the stored row had audiences (granted by a billing
   recompute after that copy was read), so the stored audiences survived until
   the next recompute.
8. **Cancels every paid membership** and drops the stored provider customer and
   subscription ids. Without this, a late webhook or the nightly reconcile would
   recompute entitlements and re-grant access to the erased account. An
   operator's note on the membership goes too, and one that had already ended
   keeps the date it ended. If the memberships cannot be read, or any one of
   them cannot be canceled, on any site, the erasure fails and changes nothing,
   so it can be run again (#3991); the log names the site whose membership
   could not be canceled, never a provider id. Before this, a refused
   cancellation went unnoticed: the erasure reported success and left the
   membership as it was.
9. **Blanks their name in other people's in-app notifications** — nulls
   `actor_name` and `actor_id` on every `notifications` row the user caused, on
   every site. The name was copied into each recipient's inbox when the event
   happened, so scrubbing `users.name` alone left it there. The rows stay and
   render a neutral "An editor".

10. **Scrubs the security log** (`security_events`, #2241) on every site: on
    each event the user acted in it nulls `actor_id`, `actor_label` (the email
    snapshot), `ip` and `user_agent`; on each event that names them as its target
    it nulls `target_id`; and it empties `metadata` on every event it touches. The
    event itself (type and time) stays. The instance security log
    (`instance_security_events`, #2541) is scrubbed the same way in the same
    sweep. If any site's sweep, or the instance log's, fails, the erasure
    fails and changes nothing, so it can be run again. See [Security log](security-events.md#privacy-ip-addresses-erasure-and-staging).
11. **Deletes its Web Push subscriptions** (#2514): each is a way to reach the
    person's device, and nothing needs it once they are gone.
12. **Deletes its private saved views** (#2514), on every site. Shared views
    are the team's filters and stay, as authored content does; their owner is
    the anonymized account, which names nobody.
13. **Deletes the notifications addressed to it** (#2514), on every site: its
    own inbox, which nobody can sign in to read any more. If any site's delete
    fails, the erasure fails and changes nothing, so it can be run again.
14. **Deletes the newsletter subscriptions linked to it** (#2991), on every
    site and in any status (pending, confirmed or unsubscribed), with their
    segment memberships. Before this, a confirmed subscription kept mailing the
    person's real address after the erasure. A newsletter delivery already
    queued to one of those rows is canceled when it comes to run, and the
    billing sync never links an erased account to a list again. If any site's
    delete fails, the erasure fails and changes nothing, so it can be run
    again.
15. **Demotes every site membership** (#2774). Each `org_memberships` row of
    the account stays, as the record of who belonged where, but grants
    nothing: its tier drops to `:viewer`, and its temporary tier and its
    audiences are cleared. Its status is kept, and so are its type scopes,
    field grants and custom role, which only ever narrow what a tier allows.
    Why the rows are kept and demoted, and not deleted, marked with a new
    status, marked `:rejected` or stripped of their scopes:
    [ADR 0076](decisions/0076-an-erased-accounts-site-memberships-are-kept-and-demoted-in-place-not-deleted.md).
    The demotion writes no role-change event to the security log. Before
    this, the row kept its tier, so the tombstone stayed a site admin or
    editor on the rosters below and kept reading gated content.
16. **Withholds its account mail still waiting to run, and strips its address
    from finished mail jobs** (#3019, #3035). Every account mail job for the
    account that has not finished, a running one included, loses its address
    and its message and is completed unsent when it runs
    ([Account mail still waiting to run](#account-mail-still-waiting-to-run)).
    Every completed, canceled or discarded job on the `mail` queue for the
    account, or addressed to the address it held before step 1 (matched
    case-insensitively), loses its `to`. Until the Pruner deletes those rows
    (7 days after each job finished), the delivery panels on `/editor/mail`
    and `/editor/site-mail` list such a failure under the domain "unknown".
    Mail to the address but not for the account (an invitation, a newsletter
    confirmation) that has not run yet is left alone. So is a waiting job
    queued by a release before 1.11, which keeps its address and message
    until it runs and is cancelled unsent (#3045); see
    [What erasure does not reach](#what-erasure-does-not-reach).
17. **Takes its address off the mail suppression lists** (#3036): the rows
    for the address it held before step 1 are deleted from the instance list
    and from every site's list, matched case-insensitively. A row there is a
    recorded hard bounce, not a request not to be contacted, and nothing of
    the account's can be mailed once it is erased. If the address is mailed
    again by anything that checks the lists, a relay that still rejects it
    bounces it at most once more, and that bounce lists it again. If any
    list's delete fails, the erasure fails and changes nothing, so it can be
    run again; the log names the list, never the address. Why the rows are deleted rather than
    kept or hashed:
    [ADR 0091](decisions/0091-erasure-drops-the-erased-address-from-the-suppression-lists.md).

If any step fails, none of them is kept:
[When an erasure fails](#when-an-erasure-fails) has what you get back and what
each step is called in the log.

Once erased, the account is on no site's roster and has no tier or audience
anywhere, whatever a row it left still holds: it is not offered as a task
assignee, in a `:user` custom field's picker or as a review-request
recipient, and it gets no workflow or registration mail, no in-app
notification, no task-assigned notice and no task digest. Workflow and task
mail queued before the erasure is not sent either: the worker finds the
account erased when it runs (#3019). A task that names
it as assignee (one assigned before the erasure) still fires its
`task.assigned` webhook, which is the task's event, not the person's. No
one can give it a tier back: editing its membership, granting it a temporary
tier or setting its audiences is refused
(`KilnCMS.Accounts.Errors.AccountErased`), and so is changing its platform
role or audiences (`User.:manage_access`) or granting or ending a temporary
platform role (`User.:grant_temporary_role`, #3010); removing the membership
still works. A document whose `:user` custom field names the erased person is
refused with "must be a person on this site (they may have been removed from
it, or their account erased)" on its next save that changes its custom fields,
the same words as for someone removed from the site; pick another person
or clear the field. A field that holds several people keeps the erased person
in the list, shown as *Unavailable*, and is not refused.

Erasure works on an account, and an invitation is not one: an invitation to
the person's address is left as it is. To remove one, revoke it on **Team**
(`/editor/team`) or **Registrations** (`/editor/registrations`) on the invited
site, or let it expire and be pruned. An invitation the erased user *sent*
keeps pointing at their (now anonymous) account: an admin-tier one can no
longer be accepted, and none of them raises a member who already holds a lower
tier (#2451), unless that member signed up by themselves and no admin has
changed their tier since.

Newsletter subscriptions follow the same rule: erasure deletes the rows linked
to the account (step 14), and a row at the same address that was never linked
is left as it is. The billing sync links the row at a member's address on each
site where they hold a paid membership, so such a row is on a site where the
account never held one. Matching on the
address instead would delete a stranger's row wherever the address was
reused. To remove such a row, a site admin deletes it on **Newsletter**
(`/editor/newsletter`) on that site.

Accounts erased by a release before a step existed still hold what that
step removes: before #2514, their Web Push subscriptions, their private saved
views and the notifications addressed to them (steps 11 to 13), and possibly
audiences on their own row, which step 7 could miss until then; before step 14, their linked newsletter
rows; before step 15, memberships that still grant a tier, a temporary tier
or audiences; before #3991, any paid membership that step 8 failed to cancel
without saying so; and API keys that were never revoked (step 5). A background job,
`KilnCMS.Accounts.ErasureBackfill`, finishes
each of those steps the way erasure now does, about 10 minutes after the
first boot of the release that added it; see
[Newsletter](newsletter.md#accounts-erased-before-this-release). An erased
account is also left out of the legacy-audiences report
(`mix kiln.deprecations`) and its boot job, `LegacyAudiencesWorker`: it is on
no fallback, and moving it would give it a membership, which is refused.
Step 16 has no backfill: a finished account mail job addressed to someone
erased before it existed keeps the address until the Pruner deletes the row,
at most 7 days after the job finished. Account mail for someone erased
before #3035 that is still waiting to run carries no account id, so it is
cancelled unsent when it runs, and drops its address and message then (#3045). A finished workflow or task mail job
of the previous release loses it to the job args scrub
([Job args retention](#job-args-retention)).
Step 17 has no backfill either: an account erased before it existed holds
a tombstone, so nothing ties its suppression rows to it. An admin removes
such a row on `/editor/mail` (instance list) or on the site's
`/editor/site-mail`. An erasure run on a node of the previous release during
a rolling deploy keeps the rows too.

The account **row is retained** (with no personal data) so authorship links and
referential integrity in content/version history are preserved. Paid
membership rows are likewise retained, scrubbed, so the entitlement audit trail
stays referentially intact, and so are site memberships, demoted (step 15).

> **Operator action required: cancel the subscription at the payment provider.**
> Step 8 is **local only** — Kiln does not call the provider during erasure. Two
> reasons: erasure runs inside a database transaction and must not depend on a
> third party being reachable, and the same code path is used by
> `KilnCMS.Staging.Scrub` over a *clone* of production, where canceling would
> terminate real customers' billing from a staging environment.
>
> So after erasing a paying member, **cancel or refund their subscription in the
> provider's dashboard**. Until you do, they remain billed. The provider keeps
> sending webhooks for that subscription (a renewal each period, say). Kiln
> acknowledges each one and changes nothing (#2774): the membership stays
> canceled with no provider ids, and no membership event or `membership.*`
> webhook is recorded, so access is never revived; but the charge still goes
> through at the provider. Kiln keeps no
> invoices; invoice retention is the provider's obligation as controller of its
> own records.

### When an erasure fails

An erasure is all or nothing. The first step that fails stops it, and
everything it had already changed on the account is rolled back, so it can be
run again. `KilnCMS.Accounts.anonymize_user/2` then returns `{:error, error}`,
whatever the step raised or threw (#4018), and
`KilnCMS.Accounts.Errors.ErasureFailed.find(error)` gives the failure, with
the `step` and the kind of `error` as text:

```elixir
{:error, error} = KilnCMS.Accounts.anonymize_user(user, actor: admin)
failed = KilnCMS.Accounts.Errors.ErasureFailed.find(error)
failed.step   #=> :cancel_memberships
failed.error  #=> "rolled back (Ash.Error.Unknown.UnknownError)"
```

The same is logged at error level, with a stack trace when the step raised or
threw:

```text
account erasure failed at step cancel_memberships for account <id>: rolled back (Ash.Error.Unknown.UnknownError)
```

Neither quotes a value from a row, because the database's own message can
hold the address or a provider id. They name the kind of error and, for an
error straight from Postgres, its code, constraint and table. Most steps
that work site by site also log the site that failed, on a line of their own
just before.

| Step | What it was doing |
|---|---|
| `lock_account` | Locking the account's row |
| `clear_totp` | Reading the two-step sign-in columns to clear |
| `remember_address` | Reading the address the `mail` step looks for |
| `account_row` | The last-admin and registration checks, and the write of the account's own row |
| `revoke_tokens` | Revoking sessions and other stored tokens |
| `remove_identities` | Deleting single sign-on links |
| `remove_passkeys` | Deleting passkeys |
| `revoke_api_keys` | Revoking API keys |
| `clear_audiences` | Clearing the audiences on the account |
| `clear_account_grant` | Clearing a temporary platform role |
| `demote_memberships` | Demoting site memberships |
| `cancel_memberships` | Canceling paid memberships |
| `newsletter` | Deleting linked newsletter subscriptions |
| `push_subscriptions` | Deleting Web Push subscriptions |
| `saved_views` | Deleting private saved views |
| `notifications_received` | Deleting the account's own inbox |
| `mail` | Withholding waiting mail jobs, stripping finished ones, and clearing the suppression lists |
| `history` | Removing the actor from content history events |
| `billing_events` | Removing the actor from paid membership events |
| `notifications_caused` | Blanking the name in other people's inboxes |
| `security_log` | Scrubbing the security logs |

The steps are listed in the order they run, which is not the order of the
numbered list above. The checks under `account_row` are the exception: they
run first.

A refusal is not a failed step and keeps its own error: the last admin, for
example, or an actor who may not erase the account. If the transaction itself
can't be opened or committed, because the database is unreachable, say,
`anonymize_user/2` still raises, from `DBConnection`.

### What erasure does not reach

Erasure works on the account and what is linked to it. These hold personal
data about the person that it leaves as it is:

- **Form submissions.** A submission is not linked to an account, so erasing
  the account leaves the ones the person sent. They stay until an admin
  deletes them on the form's **Entries** tab, until the form's retention
  passes, or, if marked spam, until the 30-day prune. To erase them with the
  account, an admin of each site uses **Erase a visitor's entries** on
  **Forms → Form settings** with the person's address
  ([Erase entries by email address](forms.md#erase-entries-by-email-address)).
  That deletes every entry on the site where an answer is exactly the
  address, but not an address inside a longer answer, mail already sent, a
  `form.submitted` webhook delivery already made (the receiver keeps it, and
  so does the delivery log until it is pruned) or a CSV already exported.
  Account erasure doesn't do this itself: matching the address across sites
  would delete entries other sites hold, without their admins
  ([ADR 0110](decisions/0110-form-retention-is-its-own-subsystem-with-a-cutoff-free-action-and-exports-and-account-erasure-stay-out-of-it.md)).
- **Webhook delivery payloads.** A `form.submitted` or `membership.*`
  payload that named them stays in the delivery log until it is pruned, 30
  days by default, and no single row can be deleted before then
  ([#2994](https://github.com/The-Verscienta/kiln_cms/issues/2994)).
- **Account mail already being sent.** A job that is running when the
  erasure commits may have checked its recipient before the commit, and can
  then still deliver to the old address. A later attempt of the same
  job is withheld
  ([Account mail still waiting to run](#account-mail-still-waiting-to-run)).
- **Mail queued by a release before 1.11 that is still waiting.** It names no
  account, so erasure leaves it, and the row keeps the address and the sealed
  message until the job runs and is cancelled unsent (#3045), or until the
  Pruner deletes the row
  ([Account mail still waiting to run](#account-mail-still-waiting-to-run)).
  A node on 1.19.1 or earlier, during a rolling deploy or after a rollback,
  sends it to the old address instead. Check that none is left before you
  start a node of the other release
  ([Account mail that names its account](releasing.md#account-mail-that-names-its-account)).
- **Mail to the address that is not account mail.** A site invitation, a
  newsletter confirmation or a magic link requested for a bare address is
  queued to the address, not to an account, so it is not checked against
  the account when it runs and erasure does not withhold it, as for a
  newsletter row at the address that was never linked to the account. Revoke
  a pending invitation on **Team** (`/editor/team`).
- **Backups.** A backup taken before the erasure holds everything as it was,
  until that backup is deleted under your backup retention.
- **Files attached to form entries, in a few places.** Deleting an entry
  deletes its files from the store, not from a backup, nor from a bucket that
  keeps **old versions** (versioning, object lock or soft delete): set a
  lifecycle rule there that expires them. And after the **database** is
  restored from an older backup, files stored since then have no row, so
  nothing deletes them. Their names begin with `form-`; compare the private
  store with the `storage_key` column of `form_files`, and delete by hand what
  isn't in it.
- **A backup canceled before #3029.** Its run log on **Backups**
  (`backup_runs.log`) says "Canceled by" the admin's email. Erasure leaves
  it as it is; backups canceled since say "a platform admin"
  ([#3029](https://github.com/The-Verscienta/kiln_cms/issues/3029)).

## Audit trail vs. user erasure (#219)

KilnCMS keeps two overlapping history substrates, both of which can reference a
user:

- **`document_events`** — append-only block-level events powering fine-grained
  history and time-travel. Every save that changes the live blocks of a
  document (a page, a post, a generated content type, an entry of an
  admin-defined type) appends what changed: a snapshot of the block list, or one event per
  block added, removed, updated or moved. The payloads are block content,
  drafts included, so only the organization's admins read them. Each event
  carries `actor_id`, the user who made the save (the owner, for a save
  through an API key), or nothing for a save no user made. Purging a document
  deletes its events with it. A daily job (`KilnCMS.History.PruneWorker`,
  `10 4 * * *`; `KILN_DOCUMENT_EVENT_PRUNE_CRON`) deletes each document's
  events below its newest snapshot older than 90 days
  (`KILN_DOCUMENT_EVENT_RETENTION_DAYS`; `0` keeps everything). That snapshot
  and everything after it are kept, so a document nobody has saved since
  keeps its last short log whatever its age.
- **AshPaperTrail versions** — the publish/restore snapshot anchor, which records
  the acting user and the full content at each version.

These exist for **integrity and audit** (who changed what, and the ability to
restore), which is a legitimate-interest / legal-obligation basis for retaining
some actor reference even after an erasure request. KilnCMS's policy balances the
two as follows:

- **`document_events.actor_id` is anonymized (nulled)** on erasure — the event
  (the content change) is retained, the personal link is removed.
- **PaperTrail version content is retained** as the audit record. Versions are
  not rewritten on erasure; treat them as audit data with the same retention as
  your backup/audit policy. If a regulator requires erasure to reach version
  metadata, apply a **legal-hold review** and prune versions out of band — this is
  a deliberate manual step, not automated, so an erasure cannot silently destroy
  the audit anchor.

Document your chosen audit-retention period (e.g. "content versions are retained
for N years for audit, then pruned") in your records-of-processing; KilnCMS does
not impose one because it is jurisdiction- and policy-dependent.

## Sticky assignment cookie (#984)

Content experiments (#499) are stateless by default: a variant is drawn per
request, nothing is stored, and no visitor is identified. That is what keeps the
"no cookie is recorded for visitors" claim above literally true — but it also
means a reload can show a different arm, so only a *same-page* goal
(`:form_submission`) can be attributed honestly.

**Sticky assignment** is the opt-in that trades that away:

```elixir
config :kiln_cms, KilnCMS.Experiments, sticky: true
```

| | |
|---|---|
| **What is stored** | `_kiln_ab` — one integer in `0..99`. And, only where a goal that converts on a later page is running (`content_view` or `funnel_completion`), `_kiln_ab_x` — up to four variant ids. |
| **Where** | The visitor's browser only. No database row, no log line, nothing server-side is keyed by either. |
| **How long** | 30 days by default; set `sticky_max_age_days:` to shorten it. |
| **Why** | `_kiln_ab` so a returning visitor keeps the same arm instead of re-drawing, which is what makes their behavior across a visit comparable between arms. `_kiln_ab_x` because a conversion that happens on a *later* page can only be attributed to an arm the visitor is known to have seen. |
| **Flags** | `http_only`, `SameSite=Lax`, `Path=/`, and — wherever the deployment's cookies are `Secure` — `Secure` plus the `__Host-` name prefix, so a sibling org's origin cannot plant one. |

**It is a bucket, not an identifier.** With only 100 possible values, every value
is shared by a large share of your visitors on any site with meaningful traffic,
so it cannot single anybody out. It is deliberately *not* signed or encrypted: a
signature would derive from the deployment secret and make the value unique-ish
and opaque, which is the opposite of what a bucket wants to be. A visitor who
edits it picks their own arm — exactly the power they already have by clearing it.

**`_kiln_ab_x` is the weaker claim, and it is worth stating rather than
glossing.** It names which arm you saw, so its value space is the set of arms of
the running later-page experiments — with one such experiment it tells an
observer nothing beyond which arm you are in, but with several the *combination*
starts to narrow a visitor down. That is why it is capped at four entries, why an
entry is deleted the moment it converts, and why it is written only for the one
goal that cannot work without it. It is also the only one of the two your cookie
notice needs to describe as more than a bucket.

Both cookies are minted **only on a page that is actually under experiment**, and
only when a visitor arrives without a valid one. An ordinary page — nearly every
page — sets nothing, so turning the switch on does not put a marker on your whole
site. A returning visitor's cookies are read and not re-set, so their lifetime is
bounded rather than rolling.

One operational cost, since it is easy to miss: a `content_view` or
`funnel_completion` experiment takes the **goal** page out of your CDN for its
duration as well as the experimented page, because the conversion is counted at
the origin. For a funnel goal the goal page is the funnel's *final step*.

> **Consent is yours to decide.** KilnCMS ships this off and does not render a
> consent banner. Whether these cookies — used solely to keep an A/B arm stable
> and attribute its outcome — are "strictly necessary" under your regime, and
> therefore whether you need consent before enabling them, is a judgement for
> your DPO and not a default we can make for you. If you enable them, put **both
> names** in your cookie notice, and gate the config on your consent mechanism if
> your assessment says so.

## Transport & at-rest notes

- **Session cookie** (`__Host-_kiln_cms_key` in production, `_kiln_cms_key` in
  dev, test and e2e over plain HTTP) is both **signed and encrypted** (#217), so its
  contents are neither tamperable nor readable client-side. Both salts derive
  keys from `secret_key_base`; rotating that invalidates existing sessions. The
  `__Host-` prefix keeps a sibling org's origin from shadowing it (#686).
  Since #2247 a signed-in session also holds a sign-in marker under
  `"sign_in"`: the session token's `jti`, how it signed in (`password`,
  `magic_link`, `sso`, `password_reset`, `passkey`, `remember_me`, …) and,
  when one was verified, the Unix time of the second factor. No address, no
  device and nothing about the factor itself. It lives in the cookie only, is
  never written to the database, and is cleared with the rest of the session
  at sign-out.
- **Known-device cookie** (`__Host-kiln_known_device` in production,
  `kiln_known_device` in dev, test and e2e over plain HTTP) is set only by a
  browser sign-in that completed every step, and lets that browser sign in
  to the same account on the same site again without a human-verification
  check while failed sign-ins across many accounts are under pressure
  ([Browsers that signed in before](human-verification.md#browsers-that-signed-in-before)).
  `HttpOnly`, `SameSite=Lax`, `Path=/`, no `Domain`, and `Secure` with the
  `__Host-` prefix wherever the session cookie has it; 90 days, renewed by
  each completed sign-in. It holds up to three entries, each an account's
  id, the SHA-256 of its normalised email address, the site's id, a 16-byte
  HMAC stamp over the account's id, password hash, authenticator-app
  enrolment time, erasure time and email address, and the time it was
  issued. The whole value is **encrypted** (AES-GCM, `Plug.Crypto.encrypt/4`,
  a key derived from `secret_key_base` with a salt of its own), so it is
  opaque to the browser holding it; rotating `secret_key_base` voids every
  one. **Nothing is stored on the server**: no table, no log line, no
  analytics key. It is read only on the sign-in pages, and travels, still
  encrypted, in the sign-in page's LiveView session inside the page, which
  is why those pages are sent `Cache-Control: private, no-store`. It is
  **not** cleared at sign-out. A password change or reset, an
  authenticator-app reset or new enrolment, an email change, erasure or
  deletion of the account makes its entry worthless; it then lingers in the
  browser until it expires. Never set by `POST /api/auth/sign_in`, by a
  remember-me restore, or for a visitor.
- **Content-unlock cookie** (`_kiln_unlock`, #496) — the only cookie a *visitor*
  can end up with, and only ever by typing a passphrase into a page an editor
  locked. It is signed and http-only, expires in 12 hours, and holds short-lived
  grant tokens naming *documents' passphrases* — a `sha256` of a bcrypt hash.

  It contains **no identifier of any kind**: two visitors who unlock the same
  page hold byte-identical cookies, so it cannot distinguish them and there is
  nothing in it to join to anything else. Nothing reads it but the unlock check;
  no analytics counter is keyed on it. Rotating the passphrase (or
  `secret_key_base`) invalidates every outstanding grant.

  If your policy requires a cookie banner, this is strictly-necessary state for
  a feature the visitor asked for. Deployments that never lock a page never set
  it.
- **Uploaded images are metadata-stripped on upload** (#215): EXIF/GPS, camera
  info, and the original client filename are removed from the stored original and
  every generated variant (`KilnCMS.ImageProcessor.strip_metadata/2`).
- **Media is served with `Content-Disposition: attachment` + `nosniff`** so a
  stored file can't be interpreted as active content in the app origin.

## Quick operator checklist

- [ ] Reviewed configured webhook endpoints (`/editor/webhooks`), Slack-format
      ones included: their messages live in the chat workspace.
- [ ] Reviewed the page addresses approved for read-back checks (**Page checks**,
      `/editor/webhooks`).
- [ ] Reviewed who receives each form's notification, and whether it should
      hold the answers or only a link
      ([Choose what the notification contains](forms.md#choose-what-the-notification-contains)).
- [ ] Reviewed the other sites forms may redirect to
      (`/editor/forms/settings`) and checked what those sites collect
      ([Form redirects](#form-redirects-opt-in-per-form)).
- [ ] Decided on the calls that are on by default (the update check, the
      plugin health check, crawler verification and its published IP lists,
      the breached-password check), and listed the ones you keep, or set
      their switches ([Optional subprocessors](#optional-subprocessors)).
- [ ] Decided on Meilisearch / S3 / Stripe — listed as subprocessors if enabled.
- [ ] If memberships are sold: know that erasing a member does **not** cancel
      their subscription at the provider — do that in the provider's dashboard.
- [ ] Set `search_analytics.retention_days`, `view_analytics.retention_days`
      (shared by daily view and referrer buckets) and `trash.retention_days`
      to policy.
- [ ] Decided whether referrer attribution is worth enabling
      (`KILN_ANALYTICS_REFERRERS`, off by default, #619).
- [ ] Decided whether [sticky A/B assignment](#sticky-assignment-cookie-984) is
      worth a visitor cookie (`sticky:`, off by default, #984) — and if so,
      whether your regime wants consent for it first.
- [ ] Documented your content-version (PaperTrail) audit-retention period.
- [ ] Know the two subject-rights paths: self-export (`/editor/settings`) and
      admin erasure (`anonymize_user`), and
      [what erasure does not reach](#what-erasure-does-not-reach), which you
      remove by hand.

## Staging / preview environments

Non-production copies of the database are a privacy concern too: a naive `pg_dump`
of production carries every editor's email, live API keys, webhook signing secrets and URLs,
the DKIM private key, **and live payment-provider credentials and subscription
ids** into a less-locked-down box. KilnCMS ships a **scrub** that
reuses the `:anonymize` erasure action above (plus the same retention purges) to make
a clone PII-free and secret-free by default. Beyond accounts it deletes newsletter
subscribers, form submissions, both mail suppression lists, federation followers,
deliveries and keys, push subscriptions, idempotency keys, the webhook delivery log
and every queued job, whose args carry recipients and payloads. A table that a
plugin or the overlay adds must be declared (purged, rewritten or kept with a
reason), or the scrub refuses before it changes anything
([Plugin tables](staging-environments.md#plugin-tables)). A clone scrubbed by a
release before 1.11 kept most of these: re-scrub it before you share it. See
[`staging-environments.md`](staging-environments.md), which lists every table it
touches and [what it keeps](staging-environments.md#what-the-scrub-keeps).
